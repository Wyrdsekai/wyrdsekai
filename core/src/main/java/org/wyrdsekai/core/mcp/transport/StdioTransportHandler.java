package org.wyrdsekai.core.mcp.transport;

import com.fasterxml.jackson.databind.ObjectMapper;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.wyrdsekai.common.util.Json;
import org.wyrdsekai.core.mcp.protocol.JsonRpcMessage;
import org.wyrdsekai.core.security.SubprocessEnv;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

// MCP transport over stdin/stdout of a child process.
// The primary transport for most MCP servers in the ecosystem.
public class StdioTransportHandler implements McpTransportHandler {

    private static final Logger log = LoggerFactory.getLogger(StdioTransportHandler.class);
    private static final String PROTOCOL_VERSION = "2024-11-05";

    /**
     * An MCP server started as a child gets a clean environment plus the names its
     * service entry lists in {@code pass_env} (and the {@code env} this handler was given):
     * the daemon's credentials never reach it by inheritance.
     */
    static final SubprocessEnv ENV = SubprocessEnv.of(
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "NODE_EXTRA_CA_CERTS", "JAVA_HOME");

    private final String command;
    private final List<String> args;
    private final Map<String, String> env;
    private final ObjectMapper mapper = Json.mapper();
    private final AtomicLong nextId = new AtomicLong(1);
    private final Object ioLock = new Object();

    private volatile Process process;
    private BufferedWriter stdin;
    private BufferedReader stdout;
    private volatile boolean everInitialized = false;
    private volatile boolean initialized = false;
    private volatile boolean closed = false;

    public StdioTransportHandler(String command, List<String> args, Map<String, String> env) {
        this.command = command;
        this.args = args != null ? args : List.of();
        this.env = env != null ? env : Map.of();
    }

    private void ensureStartedLocked() throws IOException {
        if (closed) {
            throw new IOException("MCP stdio transport is closed");
        }
        if (process != null && process.isAlive()) {
            return;
        }
        destroyProcessLocked();

        var cmdList = new ArrayList<String>();
        cmdList.add(command);
        cmdList.addAll(args);

        var pb = processBuilder(cmdList, env);

        process = pb.start();
        stdin = new BufferedWriter(new OutputStreamWriter(process.getOutputStream()));
        stdout = new BufferedReader(new InputStreamReader(process.getInputStream()));
        initialized = false;

        log.info("MCP stdio process started: {} (PID {})", command, process.pid());
    }

    private JsonRpcMessage.InitializeResult initializeLocked() throws IOException {
        ensureStartedLocked();

        var request = JsonRpcMessage.Request.create(nextId.getAndIncrement(), "initialize",
            Map.of(
                "protocolVersion", PROTOCOL_VERSION,
                "capabilities", Map.of(),
                "clientInfo", Map.of("name", "wyrdsekai", "version", "1.0")
            ));

        var response = sendRequestRawLocked(request);
        if (response.isError()) {
            throw new IOException("MCP initialize failed: " + response.error().message());
        }

        // Send initialized notification (no response expected)
        var notification = Map.of("jsonrpc", "2.0", "method", "notifications/initialized");
        var notifJson = mapper.writeValueAsString(notification);
        stdin.write(notifJson);
        stdin.newLine();
        stdin.flush();

        initialized = true;
        return mapper.convertValue(response.result(), JsonRpcMessage.InitializeResult.class);
    }

    private void ensureReadyLocked() throws IOException {
        if (closed) {
            throw new IOException("MCP stdio transport is closed");
        }
        boolean alive = process != null && process.isAlive();
        if (everInitialized) {
            if (!alive || !initialized) {
                if (process != null && !alive) {
                    log.info("MCP stdio process {} exited — restarting and re-initializing", command);
                }
                initializeLocked();
            }
        } else if (!alive) {
            ensureStartedLocked();
        }
    }

    private JsonRpcMessage.Response sendWithReconnectLocked(String method, Map<String, Object> params) throws IOException {
        ensureReadyLocked();
        var request = JsonRpcMessage.Request.create(nextId.getAndIncrement(), method, params);
        try {
            return sendRequestRawLocked(request);
        } catch (IOException e) {
            if (closed) {
                throw e;
            }
            log.warn("MCP stdio {} on '{}' failed ({}) — restarting child and retrying once",
                method, command, e.getMessage());
            destroyProcessLocked();
            if (everInitialized) {
                initializeLocked();
            } else {
                ensureStartedLocked();
            }
            var retry = JsonRpcMessage.Request.create(nextId.getAndIncrement(), method, params);
            return sendRequestRawLocked(retry);
        }
    }

    private JsonRpcMessage.Response sendRequestRawLocked(JsonRpcMessage.Request request) throws IOException {
        var json = mapper.writeValueAsString(request);
        stdin.write(json);
        stdin.newLine();
        stdin.flush();

        var responseLine = stdout.readLine();
        if (responseLine == null) {
            throw new IOException("MCP process closed stdout unexpectedly");
        }
        return mapper.readValue(responseLine, JsonRpcMessage.Response.class);
    }

    private void destroyProcessLocked() {
        var p = process;
        process = null;
        initialized = false;
        if (stdin != null) {
            try {
                stdin.close();
            } catch (IOException ignored) {}
            stdin = null;
        }
        if (stdout != null) {
            try {
                stdout.close();
            } catch (IOException ignored) {}
            stdout = null;
        }
        if (p != null && p.isAlive()) {
            log.info("Shutting down MCP stdio process: {} (PID {})", command, p.pid());
            p.destroyForcibly();
            try {
                p.waitFor(5, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    /** The child's process builder: a clean environment, then this service's own {@code env}. */
    static ProcessBuilder processBuilder(List<String> command, Map<String, String> env) {
        var pb = ENV.builder(command);
        pb.redirectErrorStream(false);
        if (env != null) env.forEach((k, v) -> pb.environment().put(k, v));
        return pb;
    }

    @Override
    public JsonRpcMessage.InitializeResult initialize() throws Exception {
        synchronized (ioLock) {
            closed = false;
            everInitialized = true;
            return initializeLocked();
        }
    }

    @Override
    public JsonRpcMessage.ToolListResult listTools(String cursor) throws Exception {
        synchronized (ioLock) {
            var params = new HashMap<String, Object>();
            if (cursor != null) params.put("cursor", cursor);

            var response = sendWithReconnectLocked("tools/list", params);
            if (response.isError()) {
                throw new IOException("tools/list failed: " + response.error().message());
            }
            return mapper.convertValue(response.result(), JsonRpcMessage.ToolListResult.class);
        }
    }

    @Override
    public JsonRpcMessage.ToolCallResult callTool(String toolName, Map<String, Object> arguments) throws Exception {
        synchronized (ioLock) {
            var response = sendWithReconnectLocked("tools/call",
                Map.of("name", toolName, "arguments", arguments != null ? arguments : Map.of()));
            if (response.isError()) {
                throw McpToolException.fromRpcError(toolName, response.error());
            }
            return mapper.convertValue(response.result(), JsonRpcMessage.ToolCallResult.class);
        }
    }

    @Override
    public JsonRpcMessage.Response sendRequest(JsonRpcMessage.Request request) throws Exception {
        synchronized (ioLock) {
            ensureStartedLocked();
            return sendRequestRawLocked(request);
        }
    }

    @Override
    public boolean isAlive() {
        var p = process;
        return p != null && p.isAlive();
    }

    @Override
    public void close() throws Exception {
        synchronized (ioLock) {
            closed = true;
            destroyProcessLocked();
        }
    }
}
