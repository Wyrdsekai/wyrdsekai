package org.wyrdsekai.core.inference;

import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.wyrdsekai.common.util.Json;
import org.wyrdsekai.core.hermod.HermodClient;
import org.wyrdsekai.core.hermod.HermodHttpCarrier;

import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.time.Clock;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * E2E over real HTTP: {@link MeshDispatch} → {@link HermodHttpCarrier} →
 * {@link HermodClient} → Hermod 0.4.0 {@code /v1/chat/completions} → answer
 * back. Verifies {@code /v1} URL normalization, {@code chat_template_kwargs}
 * preservation, {@code max_tokens} capping, and clean fallback on 413/429/503.
 */
class AnErrandRidesToRealInferenceAndBackTest {

    private static final String KEY = "hermod-errand-key";
    static HttpServer server;
    static int port;
    static volatile String lastPath = "";
    static volatile String lastBody = "";
    static final AtomicInteger nextChatStatus = new AtomicInteger(200);

    @BeforeAll
    static void inferenceStub() throws Exception {
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        port = server.getAddress().getPort();
        server.createContext("/v1/models", ex -> {
            var body = "{\"object\":\"list\",\"data\":[{\"id\":\"stub\",\"object\":\"model\"}]}"
                .getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().add("Content-Type", "application/json");
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.createContext("/v1/chat/completions", ex -> {
            lastPath = ex.getRequestURI().getPath();
            lastBody = new String(ex.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
            int code = nextChatStatus.get();
            if (code != 200) {
                var err = ("{\"error\":{\"message\":\"status " + code + "\"}}").getBytes(StandardCharsets.UTF_8);
                ex.getResponseHeaders().add("Content-Type", "application/json");
                ex.sendResponseHeaders(code, err.length);
                try (OutputStream os = ex.getResponseBody()) { os.write(err); }
                return;
            }
            var body = """
                {"choices":[{"index":0,"finish_reason":"stop",
                  "message":{"role":"assistant","content":"the answer, carried home"}}]}
                """.getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().add("Content-Type", "application/json");
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.start();
    }

    @AfterEach
    void reset() {
        nextChatStatus.set(200);
        MeshDispatch.install(null);
    }

    @AfterAll
    static void stop() {
        server.stop(0);
    }

    @Test
    void theFullRideNormalizesBaseUrlAndPreservesChatTemplateKwargs() throws Exception {
        // Trailing /v1 must normalize so we never send /v1/v1/chat/completions.
        var client = new HermodClient("http://127.0.0.1:" + port + "/v1", KEY, "stub",
            Duration.ofSeconds(10), Duration.ofSeconds(15), Clock.systemUTC());
        MeshDispatch.install(new HermodHttpCarrier(client));

        var payload = Json.mapper().writeValueAsString(Map.of(
            "model", "default",
            "messages", List.of(Map.of("role", "user", "content", "hello from the house")),
            "max_tokens", 2048,
            "chat_template_kwargs", Map.of("enable_thinking", false)));

        var result = MeshDispatch.installed().carryChat(payload, 256);

        assertNotNull(result);
        assertTrue(result.contains("the answer, carried home"), result);
        assertEquals("/v1/chat/completions", lastPath);
        assertTrue(lastBody.contains("\"enable_thinking\":false"), lastBody);
        assertEquals(256, Json.mapper().readTree(lastBody).path("max_tokens").asInt());
    }

    @Test
    void anOversizedOrBusyRefusalHandsTheTurnBackCleanly() {
        var client = new HermodClient("http://127.0.0.1:" + port, KEY, "stub",
            Duration.ofSeconds(10), Duration.ofSeconds(15), Clock.systemUTC());
        MeshDispatch.install(new HermodHttpCarrier(client));

        for (int status : List.of(413, 429, 503)) {
            nextChatStatus.set(status);
            var out = MeshDispatch.installed().carryChat(
                "{\"model\":\"stub\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}", 128);
            assertNull(out, "HTTP " + status + " must return null so caller falls back locally");
        }
    }
}
