package org.wyrdsekai.core.inference;

import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterAll;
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

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * The full-request ride over Hermod 0.4.0: a ChatRequest WITH TOOLS
 * rides {@link HermodHttpCarrier} through {@link HermodClient} to
 * {@code /v1/chat/completions} with Bearer auth, receives an OpenAI
 * {@code tool_calls} reply, and folds ReAct-parseably via
 * {@link InferenceRouter#foldedContent}.
 */
class ABunshinTurnRidesTheMeshWithItsToolsTest {

    private static final String KEY = "hermod-bunshin-key";
    static HttpServer server;
    static int port;
    static volatile String lastBody = "";
    static volatile String lastAuth = "";

    @BeforeAll
    static void stub() throws Exception {
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        port = server.getAddress().getPort();
        server.createContext("/v1/models", ex -> {
            var body = """
                {"object":"list","data":[{"id":"qwen-35b","object":"model"}]}
                """.getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().add("Content-Type", "application/json");
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.createContext("/v1/chat/completions", ex -> {
            lastAuth = ex.getRequestHeaders().getFirst("Authorization");
            lastBody = new String(ex.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
            var body = """
                {"choices":[{"index":0,"finish_reason":"tool_calls","message":{
                  "role":"assistant","content":"checking the library",
                  "tool_calls":[{"id":"c1","type":"function","function":{
                    "name":"library_card","arguments":"{\\"query\\":\\"vel shara\\"}"}}]}}],
                 "usage":{"prompt_tokens":10,"completion_tokens":5}}
                """.getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().add("Content-Type", "application/json");
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.start();
    }

    @AfterAll
    static void stop() {
        server.stop(0);
    }

    @Test
    void toolsSurviveTheRideAndFoldLikeTheRouter() throws Exception {
        var client = new HermodClient("http://127.0.0.1:" + port, KEY, "",
            Duration.ofSeconds(10), Duration.ofSeconds(15), Clock.systemUTC());
        var carrier = new HermodHttpCarrier(client);

        var tools = List.of(InferenceClient.ToolDefinition.function(
            "library_card", "search the library", Json.mapper().createObjectNode()));
        var request = new InferenceClient.ChatRequest("default",
            List.of(new InferenceClient.ChatMessage("user", "find the vel shara")),
            256, 0.5, null, null, null, null, tools, "auto", null, null);

        var output = carrier.carryChat(Json.mapper().writeValueAsString(request), 256);
        assertNotNull(output, "carrier returned a reply");
        assertEquals("Bearer " + KEY, lastAuth, "Program Bearer key was sent");
        assertTrue(lastBody.contains("library_card"), "tool definitions reached Hermod");
        assertTrue(lastBody.contains("\"qwen-35b\""), "default model resolved to advertised model");

        var resp = Json.mapper().readValue(output, InferenceClient.ChatResponse.class);
        var folded = InferenceRouter.foldedContent(resp);
        assertTrue(folded.contains("checking the library"), folded);
        assertTrue(folded.contains("\"action\":\"library_card\""), folded);
        assertTrue(folded.contains("vel shara"), folded);
    }
}
