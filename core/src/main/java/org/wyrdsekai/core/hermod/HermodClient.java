package org.wyrdsekai.core.hermod;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.wyrdsekai.common.util.Json;
import org.wyrdsekai.core.config.WyrdConfig;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.function.Function;
import java.util.regex.Pattern;

/**
 * HTTP client for a standalone Hermod 0.4.0 house daemon's local Program API
 * ({@code http://127.0.0.1:4220/v1}, authenticated with {@code Authorization: Bearer hermod-...}).
 *
 * <p>Wyrdsekai participates as a Program of the House: it talks only over this local
 * HTTP contract ({@code GET /v1/models}, {@code POST /v1/chat/completions},
 * {@code POST /v1/house/<what>}). Hermod enforces all grants, token limits, yield-on-demand,
 * and human-confirmed proposals on its side; Wyrdsekai never embeds a duplicate house list
 * or touches Hermod's NATS bus.</p>
 */
public final class HermodClient {

    private static final Logger log = LoggerFactory.getLogger(HermodClient.class);

    public static final String DEFAULT_URL = "http://127.0.0.1:4220";
    public static final String SAFE_KEY_SLOT = "hermod.program.key";
    public static final String DEFAULT_KEY_FILENAME = "hermod.key";
    private static final Duration DEFAULT_MODEL_CACHE_TTL = Duration.ofSeconds(15);
    private static final Duration DEFAULT_REQUEST_TIMEOUT = Duration.ofSeconds(120);
    private static final Duration PROBE_TIMEOUT = Duration.ofSeconds(5);
    private static final Duration SERVE_TIMEOUT = Duration.ofSeconds(35);
    private static final Pattern HERMOD_KEY_TOKEN = Pattern.compile("\\b(hermod-[A-Za-z0-9_-]+)\\b");

    /** Outcome of {@code POST /v1/chat/completions}. */
    public sealed interface ChatOutcome permits ChatOutcome.Ok, ChatOutcome.Declined, ChatOutcome.Failed {
        /** Model answered with HTTP 200 and an OpenAI-shaped completion body. */
        record Ok(String body) implements ChatOutcome {}
        /** Normal refusal (404 no model, 413 too large, 429 limit reached, 503 cards busy). */
        record Declined(int status, String reason) implements ChatOutcome {}
        /** Transport, auth, or upstream error. */
        record Failed(int status, String reason) implements ChatOutcome {}
    }

    /** One grant sentence returned by {@code POST /v1/house/can}. */
    public record GrantLine(String id, String text) {}

    /** Identity returned by {@code POST /v1/house/me}. */
    public record HouseIdentity(String person, String house) {}

    /** One proposal record returned by {@code POST /v1/house/proposed}. */
    public record ProposalLine(int number, String change, String at, String became) {}

    /** Outcome of {@code POST /v1/house/propose}. */
    public record ProposalResult(int number, String text) {}

    /** One incoming question delivered by {@code POST /v1/house/serve}. */
    public record Question(
        String id,
        String person,
        String key,
        String machine,
        String text,
        String frame,
        boolean pieces
    ) {}

    /** Thrown when {@code POST /v1/house/<what>} returns a non-200 status. */
    public static final class RefusedException extends IOException {
        private final int status;

        public RefusedException(int status, String message) {
            super(message);
            this.status = status;
        }

        public int status() {
            return status;
        }
    }

    private final String baseUrl;
    private final String programKey;
    private final String preferredModel;
    private final Duration timeout;
    private final Duration modelCacheTtl;
    private final Clock clock;
    private final HttpClient http;

    private volatile List<String> cachedModels = List.of();
    private volatile Instant modelsFetchedAt = Instant.EPOCH;
    private volatile boolean lastReachable = false;

    public HermodClient(String baseUrl, String programKey) {
        this(baseUrl, programKey, "", DEFAULT_REQUEST_TIMEOUT, DEFAULT_MODEL_CACHE_TTL, Clock.systemUTC());
    }

    public HermodClient(String baseUrl, String programKey, String preferredModel,
                        Duration timeout, Duration modelCacheTtl, Clock clock) {
        this.baseUrl = normalizeBaseUrl(baseUrl);
        this.programKey = programKey == null ? "" : programKey.strip();
        this.preferredModel = preferredModel == null ? "" : preferredModel.strip();
        this.timeout = timeout != null ? timeout : DEFAULT_REQUEST_TIMEOUT;
        this.modelCacheTtl = modelCacheTtl != null ? modelCacheTtl : DEFAULT_MODEL_CACHE_TTL;
        this.clock = clock != null ? clock : Clock.systemUTC();
        this.http = HttpClient.newBuilder()
            .version(HttpClient.Version.HTTP_1_1)
            .connectTimeout(Duration.ofSeconds(5))
            .build();
    }

    /** Strip trailing slashes and a trailing {@code /v1} so callers can pass either form. */
    public static String normalizeBaseUrl(String raw) {
        var b = raw == null || raw.isBlank() ? DEFAULT_URL : raw.strip();
        while (b.endsWith("/")) {
            b = b.substring(0, b.length() - 1);
        }
        if (b.endsWith("/v1")) {
            b = b.substring(0, b.length() - 3);
        }
        return b;
    }

    /**
     * Resolve the Hermod program key in priority order: explicit config/env ({@code WYRDSEKAI_HERMOD_KEY}),
     * TheSafe slot ({@code hermod.program.key}), then key file ({@code WYRDSEKAI_HERMOD_KEY_FILE} or
     * {@code <dataDir>/hermod.key}). Never logs the key.
     */
    public static Optional<String> resolveKey(WyrdConfig config,
                                              Function<String, String> safeReader,
                                              Path dataDir) {
        return resolveKey(
            config != null ? config.hermodKey() : null,
            config != null ? config.hermodKeyFile() : null,
            safeReader,
            dataDir);
    }

    static Optional<String> resolveKey(String directKey,
                                       String keyFilePath,
                                       Function<String, String> safeReader,
                                       Path dataDir) {
        if (directKey != null && !directKey.isBlank()) {
            return Optional.of(directKey.strip());
        }
        if (safeReader != null) {
            try {
                var fromSafe = safeReader.apply(SAFE_KEY_SLOT);
                if (fromSafe != null && !fromSafe.isBlank()) {
                    return Optional.of(fromSafe.strip());
                }
            } catch (RuntimeException ignored) {
                // Safe unavailable — fall through to key file.
            }
        }
        Path file = null;
        if (keyFilePath != null && !keyFilePath.isBlank()) {
            file = Path.of(keyFilePath.strip());
        } else if (dataDir != null) {
            file = dataDir.resolve(DEFAULT_KEY_FILENAME);
        }
        if (file != null && Files.isRegularFile(file)) {
            try {
                var content = extractKeyToken(Files.readString(file, StandardCharsets.UTF_8));
                if (!content.isBlank()) {
                    return Optional.of(content);
                }
            } catch (IOException e) {
                log.warn("hermod: could not read key file {}: {}", file, e.getMessage());
            }
        }
        return Optional.empty();
    }

    /**
     * Extract a {@code hermod-...} Bearer token from either a bare one-line key file or the
     * multi-line output of {@code hermod program key} ({@code key      hermod-...}).
     */
    static String extractKeyToken(String raw) {
        if (raw == null || raw.isBlank()) {
            return "";
        }
        var m = HERMOD_KEY_TOKEN.matcher(raw);
        if (m.find()) {
            return m.group(1);
        }
        return raw.strip();
    }

    public String baseUrl() {
        return baseUrl;
    }

    public String preferredModel() {
        return preferredModel;
    }

    public boolean isConfigured() {
        return !programKey.isBlank();
    }

    public boolean lastReachable() {
        return lastReachable;
    }

    /**
     * Probe the local Hermod daemon via {@code GET /v1/models}, refreshing the model cache.
     *
     * @return true when Hermod answered HTTP 200 to our Bearer key
     */
    public boolean probe() {
        if (!isConfigured()) {
            lastReachable = false;
            cachedModels = List.of();
            return false;
        }
        try {
            var req = requestBuilder("/v1/models", PROBE_TIMEOUT).GET().build();
            var resp = http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
            if (resp.statusCode() != 200) {
                lastReachable = false;
                cachedModels = List.of();
                modelsFetchedAt = clock.instant();
                return false;
            }
            cachedModels = parseModels(resp.body());
            modelsFetchedAt = clock.instant();
            lastReachable = true;
            return true;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            lastReachable = false;
            return false;
        } catch (IOException e) {
            lastReachable = false;
            cachedModels = List.of();
            modelsFetchedAt = clock.instant();
            return false;
        }
    }

    /**
     * Permitted models currently available in the house, cached for {@link #modelCacheTtl}.
     */
    public List<String> models() {
        if (!isConfigured()) {
            return List.of();
        }
        var now = clock.instant();
        if (Duration.between(modelsFetchedAt, now).compareTo(modelCacheTtl) >= 0) {
            probe();
        }
        return cachedModels;
    }

    /** Whether at least one permitted house model is currently available. */
    public boolean hasAvailableModel() {
        return !models().isEmpty();
    }

    /**
     * Forward an OpenAI-shaped chat completion JSON body to {@code POST /v1/chat/completions}.
     *
     * <p>When the body carries {@code "default"} or an empty model name, resolves it to
     * {@link #preferredModel} if configured or the first model returned by {@code GET /v1/models}.
     * Clamps {@code max_tokens} down to {@code maxTokensCap} when positive.</p>
     */
    public ChatOutcome chatCompletion(String chatRequestJson, long maxTokensCap) {
        if (!isConfigured()) {
            return new ChatOutcome.Declined(401, "hermod program key is not configured");
        }
        final String payload;
        try {
            payload = prepareChatPayload(chatRequestJson, maxTokensCap);
        } catch (IOException e) {
            return new ChatOutcome.Failed(400, "invalid chat request JSON: " + e.getMessage());
        }
        try {
            var req = requestBuilder("/v1/chat/completions", timeout)
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(payload, StandardCharsets.UTF_8))
                .build();
            var resp = http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
            int code = resp.statusCode();
            if (code == 200) {
                lastReachable = true;
                return new ChatOutcome.Ok(resp.body());
            }
            var reason = extractErrorMessage(resp.body(), "HTTP " + code);
            if (code == 404 || code == 413 || code == 429 || code == 503) {
                lastReachable = true;
                return new ChatOutcome.Declined(code, reason);
            }
            return new ChatOutcome.Failed(code, reason);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return new ChatOutcome.Declined(0, "cancelled");
        } catch (IOException e) {
            lastReachable = false;
            return new ChatOutcome.Failed(0, e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage());
        }
    }

    /**
     * Call {@code POST /v1/house/<what>} with a flat map of string arguments.
     */
    public JsonNode house(String what, Map<String, String> args) throws IOException {
        return house(what, args, timeout);
    }

    private JsonNode house(String what, Map<String, String> args, Duration reqTimeout) throws IOException {
        if (!isConfigured()) {
            throw new RefusedException(401, "hermod program key is not configured");
        }
        if (what == null || !what.matches("[a-z][a-z-]{0,31}")) {
            throw new IllegalArgumentException("invalid hermod house action: " + what);
        }
        var clean = new LinkedHashMap<String, String>();
        if (args != null) {
            for (var e : args.entrySet()) {
                if (e.getKey() != null && e.getValue() != null) {
                    clean.put(e.getKey(), e.getValue());
                }
            }
        }
        var body = Json.mapper().writeValueAsString(clean);
        try {
            var req = requestBuilder("/v1/house/" + what, reqTimeout)
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(body, StandardCharsets.UTF_8))
                .build();
            var resp = http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
            int code = resp.statusCode();
            if (code != 200) {
                throw new RefusedException(code, extractErrorMessage(resp.body(), "HTTP " + code));
            }
            lastReachable = true;
            return Json.mapper().readTree(resp.body());
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new IOException("hermod house request interrupted", e);
        }
    }

    /** {@code POST /v1/house/me}: this program's person id and house id. */
    public HouseIdentity me() throws IOException {
        var node = house("me", Map.of());
        return new HouseIdentity(node.path("person").asText(""), node.path("house").asText(""));
    }

    /** {@code POST /v1/house/can}: what this program is currently allowed to use, in sentences. */
    public List<GrantLine> can() throws IOException {
        var node = house("can", Map.of());
        var out = new ArrayList<GrantLine>();
        for (var line : node.path("lines")) {
            out.add(new GrantLine(line.path("id").asText(""), line.path("text").asText("")));
        }
        return List.copyOf(out);
    }

    /** {@code POST /v1/house/status}: raw house status object. */
    public JsonNode status() throws IOException {
        return house("status", Map.of());
    }

    /** {@code POST /v1/house/updates}: waiting machine updates object. */
    public JsonNode updates() throws IOException {
        return house("updates", Map.of());
    }

    /** {@code POST /v1/house/proposed}: this program's proposals from the last week. */
    public List<ProposalLine> proposed() throws IOException {
        var node = house("proposed", Map.of());
        var out = new ArrayList<ProposalLine>();
        for (var p : node.path("proposed")) {
            out.add(new ProposalLine(
                p.path("number").asInt(0),
                p.path("change").asText(""),
                p.path("at").asText(""),
                p.path("became").asText("")));
        }
        return List.copyOf(out);
    }

    /** {@code POST /v1/house/propose}: submit a proposal for a person to approve or decline. */
    public ProposalResult propose(Map<String, String> args) throws IOException {
        var node = house("propose", args);
        return new ProposalResult(node.path("number").asInt(0), node.path("text").asText(""));
    }

    /** {@code POST /v1/house/ask}: one-shot house model question. */
    public String ask(Map<String, String> args) throws IOException {
        return house("ask", args).path("text").asText("");
    }

    /** {@code POST /v1/house/say}: speak to another program of the house. */
    public String say(String program, String text) throws IOException {
        return house("say", Map.of("program", program, "text", text)).path("text").asText("");
    }

    /**
     * {@code POST /v1/house/serve}: long-poll for the next incoming question directed to this
     * {@code --house} Program. Hermod holds the call open up to ~20s and returns
     * {@code {"serving": true}} when idle or {@code {"serving": true, "question": {...}}}
     * when a question arrived.
     */
    public Optional<Question> serve() throws IOException {
        var node = house("serve", Map.of(), SERVE_TIMEOUT);
        var q = node.path("question");
        if (q == null || !q.isObject() || q.path("id").asText("").isBlank()) {
            return Optional.empty();
        }
        return Optional.of(new Question(
            q.path("id").asText(""),
            q.path("person").asText(""),
            q.path("key").asText(""),
            q.path("machine").asText(""),
            q.path("text").asText(""),
            q.path("frame").asText(""),
            q.path("pieces").asBoolean(false)));
    }

    /**
     * {@code POST /v1/house/serve} with {@code {"stop": ""}}: tell Hermod cleanly that this
     * Program is stopping so pending long-polls unwind immediately. Best-effort.
     */
    public void stopServing() {
        if (!isConfigured()) {
            return;
        }
        try {
            house("serve", Map.of("stop", ""), PROBE_TIMEOUT);
        } catch (IOException ignored) {
            // Best-effort on shutdown.
        }
    }

    /**
     * {@code POST /v1/house/answer}: return an answer (or failure reason) for a question
     * received from {@link #serve()}.
     *
     * @return true when Hermod accepted the answer
     */
    public boolean answer(String id, String text, String failed) throws IOException {
        if (id == null || id.isBlank()) {
            throw new IllegalArgumentException("hermod answer id is required");
        }
        var args = new LinkedHashMap<String, String>();
        args.put("id", id);
        if (failed != null && !failed.isBlank()) {
            args.put("failed", failed);
        } else {
            args.put("text", text == null ? "" : text);
        }
        return house("answer", args).path("taken").asBoolean(false);
    }

    private String prepareChatPayload(String chatRequestJson, long maxTokensCap) throws IOException {
        var tree = Json.mapper().readTree(chatRequestJson);
        if (tree == null || !tree.isObject()) {
            throw new IOException("chat request must be a JSON object");
        }
        var obj = (ObjectNode) tree;
        var requested = obj.path("model").asText("");
        if (requested.isBlank() || "default".equalsIgnoreCase(requested)) {
            var resolved = resolveModelName();
            if (!resolved.isBlank()) {
                obj.put("model", resolved);
            }
        }
        if (maxTokensCap > 0) {
            if (!obj.has("max_tokens") || obj.path("max_tokens").asLong(Long.MAX_VALUE) > maxTokensCap) {
                obj.put("max_tokens", maxTokensCap);
            }
        }
        return Json.mapper().writeValueAsString(obj);
    }

    private String resolveModelName() {
        if (!preferredModel.isBlank()) {
            return preferredModel;
        }
        var available = models();
        return available.isEmpty() ? "" : available.getFirst();
    }

    private HttpRequest.Builder requestBuilder(String path, Duration reqTimeout) {
        return HttpRequest.newBuilder()
            .uri(URI.create(baseUrl + path))
            .timeout(reqTimeout)
            .header("Authorization", "Bearer " + programKey);
    }

    private static List<String> parseModels(String body) {
        try {
            var root = Json.mapper().readTree(body);
            var out = new ArrayList<String>();
            for (var item : root.path("data")) {
                var id = item.path("id").asText("");
                if (!id.isBlank()) {
                    out.add(id);
                }
            }
            return List.copyOf(out);
        } catch (IOException e) {
            return List.of();
        }
    }

    static String extractErrorMessage(String body, String fallback) {
        if (body == null || body.isBlank()) {
            return fallback;
        }
        try {
            var root = Json.mapper().readTree(body);
            var err = root.path("error");
            if (err.isObject() && !err.path("message").asText("").isBlank()) {
                return err.path("message").asText();
            }
            if (err.isTextual() && !err.asText("").isBlank()) {
                return err.asText();
            }
        } catch (IOException ignored) {
            // Plain text response — fall through.
        }
        var trimmed = body.strip();
        return trimmed.length() > 240 ? trimmed.substring(0, 240) : trimmed;
    }
}
