package org.wyrdsekai.core.hermod;

import com.fasterxml.jackson.databind.JsonNode;
import org.wyrdsekai.core.mcp.protocol.JsonRpcMessage;
import org.wyrdsekai.core.mcp.transport.McpTransportHandler;

import java.io.IOException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * MCP transport exposing Hermod 0.4.0's eight agent tools directly over the local
 * Program HTTP API ({@code POST /v1/house/<what>}) using the program's Bearer key.
 *
 * <p>Tool names, schemas, and plain-text formatting mirror Hermod 0.4.0's own
 * {@code hermod mcp <name>} command ({@code PROGRAMS.md}), while working identically
 * for both a house program ({@code --house}) and a person's program across Linux,
 * macOS, Windows, and containers.</p>
 */
public final class HermodMcpTransport implements McpTransportHandler {

    private static final String PROTOCOL_VERSION = "2024-11-05";
    private static final String SERVER_VERSION = "0.4.0";

    private final HermodClient client;
    private volatile boolean closed;

    public HermodMcpTransport(HermodClient client) {
        this.client = client;
    }

    @Override
    public JsonRpcMessage.InitializeResult initialize() {
        return new JsonRpcMessage.InitializeResult(
            PROTOCOL_VERSION,
            Map.of("tools", Map.of()),
            new JsonRpcMessage.ServerInfo("hermod", SERVER_VERSION));
    }

    @Override
    public JsonRpcMessage.ToolListResult listTools(String cursor) {
        if (cursor != null) {
            return new JsonRpcMessage.ToolListResult(List.of(), null);
        }
        return new JsonRpcMessage.ToolListResult(List.of(
            tool("house_status",
                "Every machine of the house that is there, and the state of each thing it lends "
                    + "that you may use: free, lent, busy or coming back. Busy means that the house "
                    + "is using it; it never says why.",
                Map.of(), List.of()),
            tool("house_updates",
                "Which updates wait for each machine that you may ask, and whether a restart is due. "
                    + "You cannot bring a machine up to date yourself; propose it with propose_change, "
                    + "and a person does it, at a computer or from their phone.",
                Map.of(), List.of()),
            tool("my_proposals",
                "What became of what you proposed in the last week: each with its number, and "
                    + "whether it still waits, was signed, was done, or was put away.",
                Map.of(), List.of()),
            tool("what_may_i_do",
                "Everything you may use in this house, in sentences, each with the reason. "
                    + "If something is not in here, you may not use it, and only a person can change that.",
                Map.of(), List.of()),
            tool("ask_model",
                "Have a model of the house answer, on whichever machine has it free. It knows "
                    + "nothing but what you send. It counts against what you may use in a day.",
                orderedMap(
                    "prompt", "what it is asked",
                    "system", "how it should behave",
                    "model", "a model's name; left out, any that is free",
                    "tokens", "the most it may write; 4096 if left out"),
                List.of("prompt")),
            tool("ask_program",
                "Say something to a program of the house that answers its people, as yourself. "
                    + "It is told who asks. You must have been allowed to talk with it.",
                orderedMap(
                    "program", "the program's name in the house",
                    "text", "what you say to it"),
                List.of("program", "text")),
            tool("propose_access",
                "Propose that somebody may use something of the house. Nothing changes by it: "
                    + "the person reads what it would be and signs it or not.",
                orderedMap(
                    "who", "a person, a group, or everyone",
                    "what", "models, cards, everything, a machine, or a machine and a kind such as desk/cards",
                    "when", "hours such as 'sat 18:00-23:00'; left out, always",
                    "for", "how long, such as 2h or 3d; left out, a year",
                    "tokens", "the most in a day"),
                List.of("who", "what")),
            tool("propose_change",
                "Propose something else that a person of the house could do: end a grant, put "
                    + "somebody into a group or take them out, put somebody out, renew what ends "
                    + "soon, invite somebody, bring a machine up to date or start it again. Nothing "
                    + "changes by it: a person who could do it reads what it would be, in the house's "
                    + "words, and signs it or does it, or does not.",
                orderedMap(
                    "change", "one of: stop, group-add, group-remove, put-out, renew, invite, update, restart",
                    "id", "for stop: the digits in front of the grant, as what_may_i_do shows them",
                    "group", "for group-add and group-remove: the group",
                    "person", "for group-add, group-remove and put-out: whom",
                    "within", "for renew: what ends within so long, such as 31d",
                    "name", "for invite: what they are to be called",
                    "groups", "for invite: the groups to put them into, with commas",
                    "for", "for invite: how long they may stay, such as 7d",
                    "machine", "for update and restart: which machine"),
                List.of("change"))
        ), null);
    }

    @Override
    public JsonRpcMessage.ToolCallResult callTool(String toolName, Map<String, Object> arguments) throws Exception {
        if (closed) {
            throw new IllegalStateException("Hermod MCP transport is closed");
        }
        var args = stringifyArgs(arguments);
        try {
            if ("propose_change".equals(toolName) && "allow".equals(args.getOrDefault("change", ""))) {
                return new JsonRpcMessage.ToolCallResult(
                    List.of(new JsonRpcMessage.ContentBlock("text",
                        "to propose that somebody may use something, there is propose_access")),
                    true);
            }
            var text = switch (toolName) {
                case "house_status" -> formatStatus(client.status());
                case "house_updates" -> formatUpdates(client.updates());
                case "what_may_i_do" -> formatGrants(client.can());
                case "my_proposals" -> formatProposals(client.proposed());
                case "ask_model" -> client.ask(args);
                case "ask_program" -> {
                    var program = args.getOrDefault("program", "");
                    var line = args.getOrDefault("text", "");
                    yield client.say(program, line);
                }
                case "propose_access" -> {
                    var req = new LinkedHashMap<>(args);
                    req.put("change", "allow");
                    yield formatProposed(client.propose(req));
                }
                case "propose_change" -> formatProposed(client.propose(args));
                default -> null;
            };
            if (text == null) {
                return new JsonRpcMessage.ToolCallResult(
                    List.of(new JsonRpcMessage.ContentBlock("text", "there is no such tool: " + toolName)),
                    true);
            }
            return new JsonRpcMessage.ToolCallResult(
                List.of(new JsonRpcMessage.ContentBlock("text", text)), false);
        } catch (HermodClient.RefusedException e) {
            return new JsonRpcMessage.ToolCallResult(
                List.of(new JsonRpcMessage.ContentBlock("text", e.getMessage())), true);
        } catch (IOException e) {
            var msg = (e.getMessage() == null || e.getMessage().isBlank())
                ? "cannot reach Hermod (" + e.getClass().getSimpleName() + ")"
                : e.getMessage();
            return new JsonRpcMessage.ToolCallResult(
                List.of(new JsonRpcMessage.ContentBlock("text", msg)), true);
        }
    }

    @Override
    public JsonRpcMessage.Response sendRequest(JsonRpcMessage.Request request) {
        return new JsonRpcMessage.Response("2.0", request.id(), null,
            new JsonRpcMessage.RpcError(-32601, "direct JSON-RPC not supported on HTTP Hermod transport", null));
    }

    @Override
    public boolean isAlive() {
        return !closed && client.isConfigured();
    }

    @Override
    public void close() {
        closed = true;
    }

    static String formatStatus(JsonNode s) {
        if (s.path("house").asText("").isEmpty()) {
            return "this machine belongs to no house yet: hermod house create";
        }
        var rows = new ArrayList<String[]>();
        for (var m : s.path("machines")) {
            boolean there = m.path("there").asBoolean();
            var name = m.path("name").asText("") + (m.path("here").asBoolean() ? " (here)" : "");
            if (!there) {
                rows.add(new String[]{name, "", "away" + (m.has("heard") ? ", last heard " + m.path("heard").asText() : "")});
                continue;
            }
            if (m.path("offers").isEmpty()) {
                rows.add(new String[]{name, "", "here"});
            }
            boolean first = true;
            for (var o : m.path("offers")) {
                var state = o.path("state").asText("")
                    + (first && m.has("mine") ? " (yours " + m.path("mine").asText() + ")" : "");
                rows.add(new String[]{first ? name : "", o.path("what").asText(""), state});
                first = false;
            }
        }
        int colA = rows.stream().mapToInt(r -> r[0].length()).max().orElse(0);
        int colB = rows.stream().mapToInt(r -> r[1].length()).max().orElse(0);
        var out = new StringBuilder();
        for (var r : rows) {
            out.append(String.format("%-" + (colA + 2) + "s%-" + (colB + 2) + "s%s%n", r[0], r[1], r[2]));
        }
        if (s.path("carrier").asText("").isEmpty()) {
            out.append(s.path("carriers").asInt(0) == 0
                ? "No machine carries messages for the house yet, so the others cannot be heard.\n"
                : "No message server answers, so the others cannot be heard now.\n");
        }
        return out.toString().stripTrailing();
    }

    static String formatUpdates(JsonNode u) {
        var out = new StringBuilder();
        for (var m : u.path("machines")) {
            out.append(m.path("name").asText("")).append(": ").append(m.path("says").asText("")).append('\n');
        }
        return out.isEmpty() ? "no machine may be asked that" : out.toString().stripTrailing();
    }

    static String formatGrants(List<HermodClient.GrantLine> grants) {
        if (grants.isEmpty()) {
            return "nothing yet";
        }
        var out = new StringBuilder();
        for (var g : grants) {
            out.append(g.id()).append("  ").append(g.text()).append('\n');
        }
        return out.toString().stripTrailing();
    }

    static String formatProposals(List<HermodClient.ProposalLine> proposals) {
        if (proposals.isEmpty()) {
            return "you proposed nothing in the last week";
        }
        var out = new StringBuilder();
        for (var p : proposals) {
            out.append(p.number()).append("  ").append(p.change()).append("  ").append(p.became()).append('\n');
        }
        return out.toString().stripTrailing();
    }

    static String formatProposed(HermodClient.ProposalResult result) {
        return result.number() > 0
            ? result.text() + ". Its number: " + result.number()
            : result.text();
    }

    private static Map<String, String> stringifyArgs(Map<String, Object> arguments) {
        var out = new LinkedHashMap<String, String>();
        if (arguments != null) {
            for (var e : arguments.entrySet()) {
                if (e.getKey() != null && e.getValue() != null) {
                    out.put(e.getKey(), String.valueOf(e.getValue()));
                }
            }
        }
        return out;
    }

    private static JsonRpcMessage.McpTool tool(String name, String description,
                                               Map<String, String> fields, List<String> required) {
        var props = new LinkedHashMap<String, Object>();
        for (var e : fields.entrySet()) {
            props.put(e.getKey(), Map.of("type", "string", "description", e.getValue()));
        }
        var schema = new LinkedHashMap<String, Object>();
        schema.put("type", "object");
        schema.put("properties", props);
        if (!required.isEmpty()) {
            schema.put("required", required);
        }
        return new JsonRpcMessage.McpTool(name, description, schema);
    }

    private static Map<String, String> orderedMap(String... pairs) {
        var map = new LinkedHashMap<String, String>();
        for (int i = 0; i + 1 < pairs.length; i += 2) {
            map.put(pairs[i], pairs[i + 1]);
        }
        return map;
    }
}
