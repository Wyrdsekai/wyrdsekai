package org.wyrdsekai.core.hermod;

import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.wyrdsekai.core.item.HomeOwnerItemProvider;
import org.wyrdsekai.core.persistence.AuthService;
import org.wyrdsekai.core.test.TestDb;

import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.time.Clock;
import java.time.Duration;
import java.util.concurrent.atomic.AtomicReference;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * The Ward Room grant stone reads this program's standing grants from Hermod
 * 0.4.0's {@code /v1/house/can} and submits stop proposals via
 * {@code /v1/house/propose} (steward-only, confirmed in Hermod). When Hermod
 * is unreachable, the stone says so instead of pretending there are no grants.
 */
@Tag("integration")
class TheGrantStoneReadsTheHouseholdsTruthTest {

    private static final String KEY = "hermod-stone-key";

    private HttpServer server;
    private String baseUrl;
    private AuthService auth;
    private String stewardId;
    private String memberId;
    private final AtomicReference<String> lastProposeBody = new AtomicReference<>("");

    @BeforeEach
    void setUp() throws Exception {
        var jdbcUrl = TestDb.createInMemory();
        auth = new AuthService(jdbcUrl);
        stewardId = auth.register("steward", "password123", "Steward").orElseThrow().userId();
        memberId = auth.register("member", "password123", "Member").orElseThrow().userId();

        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        baseUrl = "http://127.0.0.1:" + server.getAddress().getPort();
        server.createContext("/v1/house/can", ex -> {
            if (!("Bearer " + KEY).equals(ex.getRequestHeaders().getFirst("Authorization"))) {
                var b = "{\"error\":\"unauthorized\"}".getBytes(StandardCharsets.UTF_8);
                ex.sendResponseHeaders(401, b.length);
                try (OutputStream os = ex.getResponseBody()) { os.write(b); }
                return;
            }
            var body = """
                {"lines":[
                  {"id":"g-1","text":"use model qwen-35b on desk"},
                  {"id":"g-2","text":"ask program librarian"}
                ]}
                """.getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().set("Content-Type", "application/json");
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.createContext("/v1/house/propose", ex -> {
            lastProposeBody.set(new String(ex.getRequestBody().readAllBytes(), StandardCharsets.UTF_8));
            var body = "{\"number\":14,\"text\":\"stop grant g-1\"}".getBytes(StandardCharsets.UTF_8);
            ex.getResponseHeaders().set("Content-Type", "application/json");
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) { os.write(body); }
        });
        server.start();
    }

    @AfterEach
    void tearDown() {
        if (server != null) server.stop(0);
    }

    private HomeOwnerItemProvider providerFor(String playerId, HermodClient client) {
        var p = new HomeOwnerItemProvider("zone", "zone", playerId, null, null).withAuth(auth);
        if (client != null) p.withHermodClient(client);
        return p;
    }

    @Test
    void standingGrantsReadFromHermodProgramApi() {
        var client = new HermodClient(baseUrl, KEY, "", Duration.ofSeconds(5), Duration.ofSeconds(15), Clock.systemUTC());
        var grants = providerFor(memberId, client).hermodGrantsList();

        assertThat(grants).hasSize(2);
        assertThat(grants.get(0)).containsEntry("grantId", "g-1")
            .containsEntry("text", "use model qwen-35b on desk")
            .containsEntry("status", "active");
        assertThat(grants.get(1)).containsEntry("grantId", "g-2");
    }

    @Test
    void stewardProposesStopAndNonStewardIsRefused() {
        var client = new HermodClient(baseUrl, KEY, "", Duration.ofSeconds(5), Duration.ofSeconds(15), Clock.systemUTC());

        var denied = providerFor(memberId, client).hermodGrantRevoke("g-1");
        assertThat(denied).containsEntry("ok", false);
        assertThat(String.valueOf(denied.get("error"))).contains("steward");
        assertThat(lastProposeBody.get()).isEmpty();

        var proposed = providerFor(stewardId, client).hermodGrantRevoke("g-1");
        assertThat(proposed).containsEntry("ok", true)
            .containsEntry("grantId", "g-1")
            .containsEntry("proposalNumber", 14);
        assertThat(lastProposeBody.get()).contains("\"change\":\"stop\"").contains("\"id\":\"g-1\"");
    }

    @Test
    void unreachableHermodReportsUnavailableHonestly() {
        server.stop(0);
        server = null;
        var client = new HermodClient(baseUrl, KEY, "", Duration.ofSeconds(2), Duration.ofSeconds(15), Clock.systemUTC());
        var grants = providerFor(stewardId, client).hermodGrantsList();

        assertThat(grants).hasSize(1);
        assertThat(grants.get(0)).containsEntry("status", "unavailable");
    }
}
