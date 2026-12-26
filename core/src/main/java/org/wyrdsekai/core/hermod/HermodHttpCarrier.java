package org.wyrdsekai.core.hermod;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.wyrdsekai.core.inference.MeshDispatch;

/**
 * {@link MeshDispatch.Carrier} backed by a standalone Hermod 0.4.0 daemon's
 * local Program HTTP API ({@code http://127.0.0.1:4220/v1}).
 *
 * <p>Replaces the retired vendored protocol-v2 NATS gossip/door carrier. Normal
 * Hermod refusals (404 no permitted model, 413 payload too large, 429 limit hit,
 * 503 cards busy or reclaimed by a person) return {@code null} cleanly so callers
 * ({@code BunshinActor}, {@code InferenceRouter.tryHousehold}) fall back to the
 * local brain.</p>
 */
public final class HermodHttpCarrier implements MeshDispatch.Carrier {

    private static final Logger log = LoggerFactory.getLogger(HermodHttpCarrier.class);

    private final HermodClient client;

    public HermodHttpCarrier(HermodClient client) {
        this.client = client;
    }

    @Override
    public String carryChat(String chatRequestJson, long tokenBudget) {
        return switch (client.chatCompletion(chatRequestJson, tokenBudget)) {
            case HermodClient.ChatOutcome.Ok ok -> ok.body();
            case HermodClient.ChatOutcome.Declined d -> {
                log.debug("hermod declined chat errand (HTTP {}): {}", d.status(), d.reason());
                yield null;
            }
            case HermodClient.ChatOutcome.Failed f -> {
                log.warn("hermod chat errand failed (HTTP {}): {}", f.status(), f.reason());
                yield null;
            }
        };
    }

    @Override
    public boolean someoneElseCanTake() {
        return client.hasAvailableModel();
    }
}
