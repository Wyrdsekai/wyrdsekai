package org.wyrdsekai.core.hermod;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.io.IOException;
import java.time.Duration;
import java.util.Objects;
import java.util.concurrent.Semaphore;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.regex.Pattern;

/**
 * Incoming Program-of-the-House door for Hermod 0.4.0.
 *
 * <p>Long-polls {@code POST /v1/house/serve} on the local Hermod daemon and dispatches each
 * incoming question to a companion handler, posting the reply back via
 * {@code POST /v1/house/answer}. Only {@code --house} programs are permitted to serve; if
 * Hermod refuses with HTTP 400/401/403 (for instance when Wyrdsekai holds a per-person key),
 * the door stops cleanly without spinning.</p>
 */
public final class HermodProgramDoor {

    private static final Logger log = LoggerFactory.getLogger(HermodProgramDoor.class);

    /** Hermod 0.4.0 caps waiting/in-flight questions per Program at 8. */
    static final int MAX_CONCURRENT_QUESTIONS = 8;
    private static final Duration DEFAULT_RETRY_BACKOFF = Duration.ofSeconds(5);
    private static final Pattern TARGET_PREFIX = Pattern.compile("^@([A-Za-z0-9_-]+)\\s+(.+)$", Pattern.DOTALL);

    /** Handles one incoming Hermod question and returns the reply text. */
    @FunctionalInterface
    public interface QuestionHandler {
        String handle(HermodClient.Question question) throws Exception;
    }

    /** Optional {@code @name message} routing parsed from an incoming question's text. */
    public record Target(String companionName, String message) {}

    private final HermodClient client;
    private final QuestionHandler handler;
    private final Duration retryBackoff;
    private final Semaphore permits = new Semaphore(MAX_CONCURRENT_QUESTIONS);
    private final AtomicBoolean running = new AtomicBoolean(false);
    private volatile Thread pollerThread;

    public HermodProgramDoor(HermodClient client, QuestionHandler handler) {
        this(client, handler, DEFAULT_RETRY_BACKOFF);
    }

    HermodProgramDoor(HermodClient client, QuestionHandler handler, Duration retryBackoff) {
        this.client = Objects.requireNonNull(client, "client");
        this.handler = Objects.requireNonNull(handler, "handler");
        this.retryBackoff = retryBackoff != null && !retryBackoff.isNegative()
            ? retryBackoff : DEFAULT_RETRY_BACKOFF;
    }

    /** Parse an optional leading {@code @<companion> <message>} prefix. */
    public static Target parseTarget(String rawText) {
        if (rawText == null || rawText.isBlank()) {
            return new Target(null, "");
        }
        var trimmed = rawText.strip();
        var m = TARGET_PREFIX.matcher(trimmed);
        if (m.matches()) {
            return new Target(m.group(1), m.group(2).strip());
        }
        return new Target(null, trimmed);
    }

    /** Start long-polling Hermod for incoming questions. Idempotent. */
    public void start() {
        if (!client.isConfigured()) {
            return;
        }
        if (!running.compareAndSet(false, true)) {
            return;
        }
        pollerThread = Thread.ofVirtual()
            .name("hermod-program-door")
            .start(this::pollLoop);
        log.info("Hermod incoming Program door started (url={})", client.baseUrl());
    }

    /** Stop polling and notify Hermod via {@code POST /v1/house/serve {"stop":""}}. */
    public void stop() {
        if (!running.compareAndSet(true, false)) {
            return;
        }
        client.stopServing();
        var t = pollerThread;
        if (t != null) {
            t.interrupt();
        }
        log.info("Hermod incoming Program door stopped");
    }

    public boolean isRunning() {
        return running.get();
    }

    private void pollLoop() {
        boolean warnedUnreachable = false;
        while (running.get()) {
            boolean acquired = false;
            try {
                permits.acquire();
                acquired = true;
                var next = client.serve();
                warnedUnreachable = false;
                if (next.isEmpty()) {
                    permits.release();
                    acquired = false;
                    continue;
                }
                var question = next.get();
                // Ownership of the permit transfers to the worker virtual thread.
                acquired = false;
                Thread.ofVirtual()
                    .name("hermod-question-" + question.id())
                    .start(() -> {
                        try {
                            dispatch(question);
                        } finally {
                            permits.release();
                        }
                    });
            } catch (HermodClient.RefusedException e) {
                if (acquired) {
                    permits.release();
                }
                if (e.status() == 400 || e.status() == 401 || e.status() == 403 || e.status() == 404) {
                    log.info("Hermod incoming Program door unavailable ({}): {} — stopping listener "
                        + "(register as a --house program to receive incoming questions)",
                        e.status(), e.getMessage());
                    running.set(false);
                    break;
                }
                log.warn("Hermod serve returned HTTP {}: {}", e.status(), e.getMessage());
                sleepBackoff();
            } catch (IOException e) {
                if (acquired) {
                    permits.release();
                }
                if (!running.get()) {
                    break;
                }
                if (!warnedUnreachable) {
                    log.warn("Hermod incoming Program door could not reach {} ({}) — retrying",
                        client.baseUrl(), e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage());
                    warnedUnreachable = true;
                }
                sleepBackoff();
            } catch (InterruptedException e) {
                if (acquired) {
                    permits.release();
                }
                Thread.currentThread().interrupt();
                break;
            } catch (RuntimeException e) {
                if (acquired) {
                    permits.release();
                }
                log.warn("Hermod incoming Program door error: {}", e.getMessage());
                sleepBackoff();
            }
        }
    }

    private void dispatch(HermodClient.Question question) {
        try {
            var reply = handler.handle(question);
            if (reply == null || reply.isBlank()) {
                client.answer(question.id(), null, "companion returned an empty reply");
            } else {
                boolean taken = client.answer(question.id(), reply, null);
                if (!taken) {
                    log.debug("Hermod did not take answer for question {} (likely expired)", question.id());
                }
            }
        } catch (Exception e) {
            var reason = e.getMessage() == null || e.getMessage().isBlank()
                ? e.getClass().getSimpleName() : e.getMessage();
            log.warn("Hermod question {} failed: {}", question.id(), reason);
            try {
                client.answer(question.id(), null, reason);
            } catch (IOException answerErr) {
                log.debug("Could not report Hermod failure for {}: {}", question.id(), answerErr.getMessage());
            }
        }
    }

    private void sleepBackoff() {
        long ms = retryBackoff.toMillis();
        if (ms <= 0 || !running.get()) {
            return;
        }
        try {
            Thread.sleep(ms);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
