package org.wyrdsekai.core.mcp.transport;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Verifies {@link StdioTransportHandler} automatically restarts a dead child process
 * (such as {@code hermod mcp}) and replays the MCP {@code initialize} handshake before
 * retrying the tool call.
 */
class StdioTransportReconnectTest {

    @Test
    void restartsChildAndReInitializesAfterChildExits(@TempDir Path dir) throws Exception {
        var counterFile = dir.resolve("starts.txt");
        var script = dir.resolve("flaky_mcp.py");
        Files.writeString(script, """
            import json, pathlib, sys

            counter = pathlib.Path(sys.argv[1])
            with counter.open("a", encoding="utf-8") as f:
                f.write("start\\n")
            run_num = len(counter.read_text(encoding="utf-8").splitlines())
            inited = False

            for raw in sys.stdin:
                line = raw.strip()
                if not line:
                    continue
                msg = json.loads(line)
                method = msg.get("method")
                req_id = msg.get("id")
                if method == "initialize":
                    inited = True
                    resp = {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "protocolVersion": "2024-11-05",
                            "capabilities": {},
                            "serverInfo": {"name": "flaky", "version": "0.1"}
                        }
                    }
                    print(json.dumps(resp), flush=True)
                elif method == "notifications/initialized":
                    continue
                elif method == "tools/call":
                    if not inited:
                        resp = {
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "error": {"code": -32002, "message": "not initialized"}
                        }
                        print(json.dumps(resp), flush=True)
                        continue
                    resp = {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "content": [{"type": "text", "text": f"ok-run-{run_num}"}],
                            "isError": False
                        }
                    }
                    print(json.dumps(resp), flush=True)
                    if run_num == 1:
                        # Simulate child exit after serving its first tool call.
                        sys.exit(0)
            """);

        var handler = new StdioTransportHandler(
            "python3", List.of(script.toString(), counterFile.toString()), Map.of());
        try {
            var init = handler.initialize();
            assertThat(init.serverInfo().name()).isEqualTo("flaky");

            var first = handler.callTool("ping", Map.of());
            assertThat(first.textContent()).isEqualTo("ok-run-1");

            // Give the first child a moment to finish exiting (tests both already-dead and mid-write cases).
            Thread.sleep(80);

            var second = handler.callTool("ping", Map.of());
            assertThat(second.textContent()).isEqualTo("ok-run-2");
            assertThat(handler.isAlive()).isTrue();

            var starts = Files.readAllLines(counterFile);
            assertThat(starts).hasSize(2);
        } finally {
            handler.close();
        }
    }
}
