package org.wyrdsekai.core.hermod;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.wyrdsekai.common.util.Json;
import org.wyrdsekai.core.inference.InferenceClient;
import org.wyrdsekai.core.mcp.McpGatewayService;
import org.wyrdsekai.core.mcp.McpKeyStore;
import org.wyrdsekai.core.mcp.McpServerManager;
import org.wyrdsekai.core.mcp.McpServiceConfig;
import org.wyrdsekai.core.mcp.McpServiceRegistry;

import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * End-to-end contract tests for Hermod 0.4.0 Program API integration:
 * key resolution, Bearer auth on /v1/models and /v1/chat/completions,
 * model-list caching, Declined/Failed classification, HermodHttpCarrier,
 * HermodMcpTransport over McpServerManager + McpGatewayService, and
 * InferenceClient.healthCheck Bearer propagation.
 */
class HermodClientAndMcpTest {

    private static final String TEST_KEY = "hermod-test-program-key";

    private HttpServer server;
    private String baseUrl;

    private final AtomicInteger modelsCalls = new AtomicInteger();
    private final AtomicReference<List<String>> advertisedModels =
        new AtomicReference<>(List.of("qwen-35b", "qwen-9b"));
    private final AtomicInteger chatStatus = new AtomicInteger(200);
    private final AtomicReference<String> lastChatBody = new AtomicReference<>("");
    private final AtomicReference<String> lastHousePath = new AtomicReference<>("");
    private final AtomicReference<String> lastHouseBody = new AtomicReference<>("");
    private final AtomicInteger houseForceStatus = new AtomicInteger(0);
    private final BlockingQueue<String> pendingServeResponses = new LinkedBlockingQueue<>();
    private final AtomicInteger serveCalls = new AtomicInteger();
    private final AtomicBoolean stopServedSeen = new AtomicBoolean(false);
    private final AtomicReference<String> lastAnswerBody = new AtomicReference<>("");
    private final AtomicReference<CountDownLatch> answerLatch = new AtomicReference<>();

    @BeforeEach
    void setUp() throws Exception {
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        baseUrl = "http://127.0.0.1:" + server.getAddress().getPort();
        server.createContext("/v1/models", this::handleModels);
        server.createContext("/v1/chat/completions", this::handleChat);
        server.createContext("/v1/house/", this::handleHouse);
        server.start();
    }

    @AfterEach
    void tearDown() {
        if (server != null) server.stop(0);
    }

    private boolean requireBearer(HttpExchange ex) throws IOException {
        var auth = ex.getRequestHeaders().getFirst("Authorization");
        if (!("Bearer " + TEST_KEY).equals(auth)) {
            send(ex, 401, "{\"error\":{\"message\":\"missing or invalid bearer key\"}}");
            return false;
        }
        return true;
    }

    private void handleModels(HttpExchange ex) throws IOException {
        if (!requireBearer(ex)) return;
        modelsCalls.incrementAndGet();
        var items = advertisedModels.get().stream()
            .map(id -> Map.of("id", id, "object", "model"))
            .toList();
        send(ex, 200, Json.mapper().writeValueAsString(Map.of("object", "list", "data", items)));
    }

    private void handleChat(HttpExchange ex) throws IOException {
        if (!requireBearer(ex)) return;
        lastChatBody.set(new String(ex.getRequestBody().readAllBytes(), StandardCharsets.UTF_8));
        int status = chatStatus.get();
        if (status != 200) {
            send(ex, status, "{\"error\":{\"message\":\"busy or refused (" + status + ")\"}}");
            return;
        }
        send(ex, 200, """
            {"id":"chatcmpl-1","object":"chat.completion","model":"qwen-35b",
             "choices":[{"index":0,"finish_reason":"stop",
               "message":{"role":"assistant","content":"carried by hermod"}}],
             "usage":{"prompt_tokens":12,"completion_tokens":4,"total_tokens":16}}
            """);
    }

    private void handleHouse(HttpExchange ex) throws IOException {
        if (!requireBearer(ex)) return;
        var path = ex.getRequestURI().getPath();
        lastHousePath.set(path);
        var raw = new String(ex.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
        lastHouseBody.set(raw);
        int forced = houseForceStatus.get();
        if (forced != 0) {
            send(ex, forced, "{\"error\":\"not allowed\"}");
            return;
        }
        var what = path.substring("/v1/house/".length());
        var resp = switch (what) {
            case "me" -> "{\"person\":\"wyrdsekai\",\"house\":\"home\"}";
            case "can" -> """
                {"lines":[
                  {"id":"g1","text":"use model qwen-35b on desk"},
                  {"id":"g2","text":"ask program librarian"}
                ]}
                """;
            case "status" -> """
                {"house":"home","carrier":"desk","carriers":1,"machines":[
                  {"name":"desk","here":true,"there":true,"offers":[
                    {"what":"model qwen-35b","state":"ready"}
                  ]}
                ]}
                """;
            case "updates" -> """
                {"machines":[{"name":"desk","says":"up to date"}]}
                """;
            case "proposed" -> """
                {"proposed":[
                  {"number":7,"change":"stop grant g2","at":"2026-12-25T10:00:00Z","became":"waiting"}
                ]}
                """;
            case "propose" -> "{\"number\":8,\"text\":\"propose recorded\"}";
            case "ask" -> "{\"text\":\"42\"}";
            case "say" -> "{\"text\":\"librarian heard you\"}";
            case "serve" -> {
                if (raw.contains("\"stop\"")) {
                    stopServedSeen.set(true);
                    yield "{\"serving\":false}";
                }
                serveCalls.incrementAndGet();
                var queued = pendingServeResponses.poll();
                if (queued != null) {
                    yield queued;
                }
                try {
                    Thread.sleep(60);
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                }
                yield "{\"serving\":true}";
            }
            case "answer" -> {
                lastAnswerBody.set(raw);
                var latch = answerLatch.get();
                if (latch != null) latch.countDown();
                yield "{\"taken\":true}";
            }
            default -> "{\"error\":\"unknown\"}";
        };
        send(ex, 200, resp);
    }

    private static void send(HttpExchange ex, int code, String body) throws IOException {
        var bytes = body.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().set("Content-Type", "application/json");
        ex.sendResponseHeaders(code, bytes.length);
        try (OutputStream os = ex.getResponseBody()) {
            os.write(bytes);
        }
    }

    /** Minimal mutable clock for testing TTL caching cleanly. */
    private static final class MutableClock extends Clock {
        private Instant now;
        MutableClock(Instant start) { this.now = start; }
        void advance(Duration d) { now = now.plus(d); }
        @Override public ZoneId getZone() { return ZoneOffset.UTC; }
        @Override public Clock withZone(ZoneId zone) { return this; }
        @Override public Instant instant() { return now; }
    }

    @Test
    void keyResolutionFollowsEnvThenSafeThenFile(@TempDir Path dataDir) throws Exception {
        var defaultFile = dataDir.resolve("hermod.key");
        Files.writeString(defaultFile, "\n  hermod-from-default-file  \n");
        var explicitFile = dataDir.resolve("custom.key");
        Files.writeString(explicitFile, "hermod-from-explicit-file\n");

        // 1. Direct env/config wins over Safe and file
        assertThat(HermodClient.resolveKey("hermod-from-env", explicitFile.toString(),
            s -> "hermod-from-safe", dataDir))
            .contains("hermod-from-env");

        // 2. The Safe wins over key file
        assertThat(HermodClient.resolveKey("", explicitFile.toString(),
            s -> "hermod.program.key".equals(s) ? "hermod-from-safe" : null, dataDir))
            .contains("hermod-from-safe");

        // 3. Explicit key file wins over default <dataDir>/hermod.key
        assertThat(HermodClient.resolveKey("", explicitFile.toString(), s -> null, dataDir))
            .contains("hermod-from-explicit-file");

        // 4. Default <dataDir>/hermod.key when neither env nor safe nor explicit file is set
        assertThat(HermodClient.resolveKey("", "", s -> null, dataDir))
            .contains("hermod-from-default-file");

        // 4b. Tolerates pasted multi-line output of `hermod program key`
        var bannerFile = dataDir.resolve("banner.key");
        Files.writeString(bannerFile, """
            For wyrdsekai, shown once. An earlier one is good no more.

              address  http://127.0.0.1:4220/v1
              key      hermod-AbC_123-xyz
            """);
        assertThat(HermodClient.resolveKey("", bannerFile.toString(), s -> null, dataDir))
            .contains("hermod-AbC_123-xyz");

        // 5. Empty when nothing is configured
        assertThat(HermodClient.resolveKey("", "", s -> null, dataDir.resolve("empty")))
            .isEmpty();
    }

    @Test
    void authModelsProbeAndCache() {
        var clock = new MutableClock(Instant.parse("2026-12-25T12:00:00Z"));
        var badClient = new HermodClient(baseUrl, "wrong-key", "", Duration.ofSeconds(5), Duration.ofSeconds(15), clock);
        assertThat(badClient.probe()).isFalse();
        assertThat(badClient.models()).isEmpty();

        var client = new HermodClient(baseUrl + "/v1/", TEST_KEY, "", Duration.ofSeconds(5), Duration.ofSeconds(15), clock);
        assertThat(client.baseUrl()).isEqualTo(baseUrl);
        assertThat(client.probe()).isTrue();
        assertThat(client.models()).containsExactly("qwen-35b", "qwen-9b");
        int callsAfterFirst = modelsCalls.get();

        // Within 15s cache TTL, models() does not hit the server again.
        clock.advance(Duration.ofSeconds(10));
        assertThat(client.models()).containsExactly("qwen-35b", "qwen-9b");
        assertThat(modelsCalls.get()).isEqualTo(callsAfterFirst);

        // Past TTL, models() refreshes.
        advertisedModels.set(List.of("qwen-9b"));
        clock.advance(Duration.ofSeconds(10));
        assertThat(client.models()).containsExactly("qwen-9b");
        assertThat(modelsCalls.get()).isEqualTo(callsAfterFirst + 1);
    }

    @Test
    void chatCompletionResolvesDefaultModelCapsTokensAndClassifiesDeclines() throws Exception {
        var client = new HermodClient(baseUrl, TEST_KEY, "", Duration.ofSeconds(5), Duration.ofSeconds(15), Clock.systemUTC());
        var reqJson = """
            {"model":"default","messages":[{"role":"user","content":"hi"}],"max_tokens":4096}
            """;

        var ok = client.chatCompletion(reqJson, 512);
        assertThat(ok).isInstanceOf(HermodClient.ChatOutcome.Ok.class);
        assertThat(((HermodClient.ChatOutcome.Ok) ok).body()).contains("carried by hermod");

        var sent = Json.mapper().readTree(lastChatBody.get());
        assertThat(sent.path("model").asText()).isEqualTo("qwen-35b");
        assertThat(sent.path("max_tokens").asInt()).isEqualTo(512);

        for (int code : List.of(404, 413, 429, 503)) {
            chatStatus.set(code);
            var declined = client.chatCompletion(reqJson, 512);
            assertThat(declined).as("HTTP %d should map to Declined", code)
                .isInstanceOf(HermodClient.ChatOutcome.Declined.class);
            assertThat(((HermodClient.ChatOutcome.Declined) declined).status()).isEqualTo(code);
        }

        chatStatus.set(502);
        var failed = client.chatCompletion(reqJson, 512);
        assertThat(failed).isInstanceOf(HermodClient.ChatOutcome.Failed.class);
    }

    @Test
    void httpCarrierReflectsAvailabilityAndFallsBackCleanly() {
        var client = new HermodClient(baseUrl, TEST_KEY, "", Duration.ofSeconds(5), Duration.ZERO, Clock.systemUTC());
        var carrier = new HermodHttpCarrier(client);

        assertThat(carrier.someoneElseCanTake()).isTrue();
        assertThat(carrier.carryChat("{\"model\":\"default\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}", 256))
            .contains("carried by hermod");

        chatStatus.set(503);
        assertThat(carrier.carryChat("{\"model\":\"default\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}", 256))
            .isNull();

        advertisedModels.set(List.of());
        assertThat(carrier.someoneElseCanTake()).isFalse();
    }

    @Test
    void mcpTransportExposesAllEightToolsThroughManagerAndGateway() throws Exception {
        var client = new HermodClient(baseUrl, TEST_KEY, "", Duration.ofSeconds(5), Duration.ofSeconds(15), Clock.systemUTC());
        var registry = new McpServiceRegistry();
        var svc = new McpServiceConfig("hermod", "Hermod", "http", baseUrl, "local", null, null, true);
        registry.register(svc);

        var manager = new McpServerManager(new McpKeyStore(k -> null));
        var gateway = new McpGatewayService(registry, McpGatewayService.handlerTransport(registry));
        manager.setGateway(gateway);
        gateway.useConnections(manager);
        gateway.setHouseholdServices(() -> Set.of("hermod"));

        var tools = manager.connect(svc, new HermodMcpTransport(client));
        assertThat(tools).containsExactlyInAnyOrder(
            "mcp__hermod__house_status", "mcp__hermod__house_updates",
            "mcp__hermod__my_proposals", "mcp__hermod__what_may_i_do",
            "mcp__hermod__ask_model", "mcp__hermod__ask_program",
            "mcp__hermod__propose_access", "mcp__hermod__propose_change");
        assertThat(manager.isConnected("hermod")).isTrue();

        assertThat(gateway.execute("mia", "home", "hermod", "house_status", Map.of()).data())
            .contains("desk (here)")
            .contains("model qwen-35b");
        assertThat(gateway.execute("mia", "home", "hermod", "house_updates", Map.of()).data())
            .contains("desk: up to date");
        assertThat(gateway.execute("mia", "home", "hermod", "what_may_i_do", Map.of()).data())
            .contains("g1  use model qwen-35b on desk")
            .contains("g2  ask program librarian");
        assertThat(gateway.execute("mia", "home", "hermod", "my_proposals", Map.of()).data())
            .contains("7  stop grant g2  waiting");
        assertThat(gateway.execute("mia", "home", "hermod", "ask_model", Map.of("prompt", "meaning?")).data())
            .isEqualTo("42");
        assertThat(gateway.execute("mia", "home", "hermod", "ask_program",
            Map.of("program", "librarian", "text", "hello")).data())
            .isEqualTo("librarian heard you");
        assertThat(gateway.execute("mia", "home", "hermod", "propose_access",
            Map.of("verb", "use", "object", "model qwen-9b")).data())
            .contains("propose recorded. Its number: 8");
        assertThat(gateway.execute("mia", "home", "hermod", "propose_change",
            Map.of("change", "stop", "id", "g2")).data())
            .contains("propose recorded. Its number: 8");

        // Hermod 0.4.0 rule: propose_change refuses "allow".
        var badChange = new HermodMcpTransport(client).callTool("propose_change", Map.of("change", "allow"));
        assertThat(badChange.isError()).isTrue();
        assertThat(badChange.textContent()).contains("propose_access");

        // HTTP 403 refusal surfaces cleanly without throwing unchecked exceptions.
        houseForceStatus.set(403);
        var refused = new HermodMcpTransport(client).callTool("ask_model", Map.of("prompt", "blocked"));
        assertThat(refused.isError()).isTrue();
        assertThat(refused.textContent()).contains("not allowed");
        assertThatThrownBy(() -> client.ask(Map.of("prompt", "blocked")))
            .isInstanceOf(HermodClient.RefusedException.class);
    }

    @Test
    void inferenceClientHealthCheckSendsBearerWhenKeyIsConfigured() {
        var withoutKey = new InferenceClient(baseUrl, "", Duration.ofSeconds(5));
        assertThat(withoutKey.healthCheck("/v1/models").join()).isFalse();

        var withKey = new InferenceClient(baseUrl, TEST_KEY, Duration.ofSeconds(5));
        assertThat(withKey.healthCheck("/v1/models").join()).isTrue();
    }

    @Test
    void programDoorDispatchesIncomingQuestionAnswersAndStopsCleanly() throws Exception {
        assertThat(HermodProgramDoor.parseTarget("@mia check the calendar"))
            .isEqualTo(new HermodProgramDoor.Target("mia", "check the calendar"));
        assertThat(HermodProgramDoor.parseTarget("  what is on the stove? "))
            .isEqualTo(new HermodProgramDoor.Target(null, "what is on the stove?"));

        var answered = new CountDownLatch(1);
        answerLatch.set(answered);
        pendingServeResponses.add("""
            {"serving":true,"question":{
              "id":"q-42","person":"alice","key":"k-1","machine":"laptop",
              "text":"@wyrd check the stove","frame":"kitchen","pieces":false
            }}
            """);

        var seenQuestion = new AtomicReference<HermodClient.Question>();
        var client = new HermodClient(baseUrl, TEST_KEY, "", Duration.ofSeconds(5), Duration.ofSeconds(15), Clock.systemUTC());
        var door = new HermodProgramDoor(client, q -> {
            seenQuestion.set(q);
            return "the kettle is warm";
        }, Duration.ofMillis(20));

        door.start();
        try {
            assertThat(answered.await(5, TimeUnit.SECONDS)).isTrue();
            assertThat(seenQuestion.get()).isNotNull();
            assertThat(seenQuestion.get().id()).isEqualTo("q-42");
            assertThat(seenQuestion.get().person()).isEqualTo("alice");
            assertThat(seenQuestion.get().frame()).isEqualTo("kitchen");

            var sent = Json.mapper().readTree(lastAnswerBody.get());
            assertThat(sent.path("id").asText()).isEqualTo("q-42");
            assertThat(sent.path("text").asText()).isEqualTo("the kettle is warm");
        } finally {
            door.stop();
        }
        assertThat(door.isRunning()).isFalse();
        assertThat(stopServedSeen.get()).isTrue();
    }

    @Test
    void programDoorStopsWithoutSpinningWhenRefusedByHermod() throws Exception {
        // Hermod 0.4.0 returns HTTP 404 ("there is no such thing for a program to ask: serve")
        // for per-person program keys and 401/403 for auth refusals; both must stop cleanly.
        for (int status : List.of(404, 403)) {
            houseForceStatus.set(status);
            var client = new HermodClient(baseUrl, TEST_KEY, "", Duration.ofSeconds(5), Duration.ofSeconds(15), Clock.systemUTC());
            var door = new HermodProgramDoor(client, q -> "unused", Duration.ofMillis(20));

            door.start();
            long deadline = System.currentTimeMillis() + 3000;
            while (door.isRunning() && System.currentTimeMillis() < deadline) {
                Thread.sleep(20);
            }
            assertThat(door.isRunning()).as("HTTP %d must stop listener cleanly", status).isFalse();
        }
        Thread.sleep(100);
        assertThat(serveCalls.get()).as("refused 404/403 must stop immediately, not spin").isZero();
    }
}
