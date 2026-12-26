package org.wyrdsekai.core.inference;

import org.wyrdsekai.core.update.ActivityGauge;
import org.wyrdsekai.core.scheduler.InferenceMetrics;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

import org.apache.pekko.actor.typed.ActorRef;
import org.apache.pekko.actor.typed.Behavior;
import org.apache.pekko.actor.typed.PostStop;
import org.apache.pekko.actor.typed.javadsl.AbstractBehavior;
import org.apache.pekko.actor.typed.javadsl.ActorContext;
import org.apache.pekko.actor.typed.javadsl.Behaviors;
import org.apache.pekko.actor.typed.javadsl.Receive;
import org.apache.pekko.actor.typed.javadsl.TimerScheduler;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import org.wyrdsekai.common.util.Json;
import org.wyrdsekai.core.agent.ActionParser;
import org.wyrdsekai.core.agent.AssembledPrompt;
import org.wyrdsekai.core.economy.CrossZoneExchange;
import org.wyrdsekai.core.economy.MeteringService;
import org.wyrdsekai.core.economy.ReferenceRates;
import org.wyrdsekai.core.economy.ResourceMeter;

import java.net.HttpURLConnection;
import java.net.URI;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.concurrent.CompletableFuture;
import java.util.HashSet;
import java.time.Instant;
import java.util.List;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.function.Consumer;
import java.util.regex.Pattern;
import org.wyrdsekai.core.body.BodyMap;
import org.wyrdsekai.core.body.BrainLimbs;
import org.wyrdsekai.core.config.WyrdConfig;

/**
 * Actor that routes inference requests to available backends.
 * Supports N backends with priority-ordered selection and automatic fallback.
 * Periodic health checks (default 30s) keep backend status current.
 */
public class InferenceRouter extends AbstractBehavior<InferenceRouter.Command> {

    /** A connected MCP service's tool, as the companion is offered it: {@code mcp__<service>__<tool>}. */
    public static final String MCP_TOOL_PREFIX = "mcp__";
    /** Where an MCP tool call's arguments go when one of them is called {@code action}. */
    public static final String MCP_ARGUMENTS = "arguments";


    private static final Logger log = LoggerFactory.getLogger(InferenceRouter.class);
    private static final String HEALTH_CHECK_TIMER = "health-check";

    // --- Protocol ---

    public sealed interface Command {}

    /** Request inference from the router. */
    public record InferRequest(
        String requestId,
        String model,           // model name (null = use default)
        String systemPrompt,
        String userMessage,
        int maxTokens,
        double temperature,
        ActorRef<InferResponse> replyTo,
        String grammar,         // GBNF grammar string (null = unconstrained)
        NowLine now             // what it knows about today (null = date and time when sent)
    ) implements Command {
        /** Backward-compatible constructor without grammar. */
        public InferRequest(String requestId, String model, String systemPrompt,
                            String userMessage, int maxTokens, double temperature,
                            ActorRef<InferResponse> replyTo) {
            this(requestId, model, systemPrompt, userMessage, maxTokens, temperature, replyTo, null);
        }
        public InferRequest(String requestId, String model, String systemPrompt,
                            String userMessage, int maxTokens, double temperature,
                            ActorRef<InferResponse> replyTo, String grammar) {
            this(requestId, model, systemPrompt, userMessage, maxTokens, temperature, replyTo,
                 grammar, null);
        }
        /** This request, saying what it knows about today (see {@link NowLine}). */
        public InferRequest withNow(NowLine now) {
            return new InferRequest(requestId, model, systemPrompt, userMessage, maxTokens,
                temperature, replyTo, grammar, now);
        }
    }

    /** Multi-turn chat request. */
    public record ChatRequest(
        String requestId,
        String model,
        List<InferenceClient.ChatMessage> messages,
        int maxTokens,
        double temperature,
        ActorRef<InferResponse> replyTo,
        String preferredBackend,   // nullable — hint for zone relay inference
        String grammar,            // GBNF grammar (llama-server, null = unconstrained)
        Object format,             // Ollama JSON Schema format (null = unconstrained)
        List<InferenceClient.ToolDefinition> tools,  // Tool calling definitions (null = no tools)
        String toolChoice,         // "auto", "required", or null (default: auto when tools present)
        Double topP,               // nullable — drive-modulated top_p (null = server default)
        Double presencePenalty,    // nullable — drive-modulated (null = server default)
        Double repetitionPenalty,  // nullable — drive-modulated (null = server default)
        boolean localOnly,         // if true, NatsRemote backends are excluded from selection
                                    // (used by cross-zone provider to prevent inference loops)
        Map<String, Double> registerMix, // Individuality V2.4 — per-agent voice register
                                    // coefficients from the TemperamentSeed; threaded to the
                                    // local provider body (lora[]/register_mix{}). null = no
                                    // voice steering (every non-voice-pass call).
        NowLine now                 // what it knows about today (null = date and time when sent)
    ) implements Command {
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend,
                          String grammar, Object format,
                          List<InferenceClient.ToolDefinition> tools, String toolChoice,
                          Double topP, Double presencePenalty, Double repetitionPenalty,
                          boolean localOnly, Map<String, Double> registerMix) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, grammar, format, tools, toolChoice,
                 topP, presencePenalty, repetitionPenalty, localOnly, registerMix, null);
        }
        /** This request, saying what it knows about today (see {@link NowLine}). */
        public ChatRequest withNow(NowLine now) {
            return new ChatRequest(requestId, model, messages, maxTokens, temperature, replyTo,
                preferredBackend, grammar, format, tools, toolChoice,
                topP, presencePenalty, repetitionPenalty, localOnly, registerMix, now);
        }
        /** Old canonical signature (pre-V2.4 register mix) — delegates with no voice steering. */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend,
                          String grammar, Object format,
                          List<InferenceClient.ToolDefinition> tools, String toolChoice,
                          Double topP, Double presencePenalty, Double repetitionPenalty,
                          boolean localOnly) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, grammar, format, tools, toolChoice,
                 topP, presencePenalty, repetitionPenalty, localOnly, null);
        }
        /**
         * build a ChatRequest from a tagged
         * {@link org.wyrdsekai.core.agent.AssembledPrompt}. The prompt's
         * {@code backendId} becomes both the {@code model} (capability hint)
         * and the {@code preferredBackend} field — the dispatcher and
         * the assembler can no longer disagree about which backend the
         * prompt was built for. Use this factory in place of constructing
         * ChatRequest directly when you have a tagged prompt.
         */
        public static ChatRequest fromPrompt(
                String requestId,
                AssembledPrompt prompt,
                int maxTokens, double temperature,
                ActorRef<InferResponse> replyTo,
                String grammar, Object format,
                List<InferenceClient.ToolDefinition> tools, String toolChoice,
                Double topP, Double presencePenalty, Double repetitionPenalty) {
            return new ChatRequest(requestId, prompt.backendId(),
                prompt.messages(), maxTokens, temperature, replyTo,
                prompt.backendId(), grammar, format, tools, toolChoice,
                topP, presencePenalty, repetitionPenalty, false);
        }

        /** {@code fromPrompt} with a per-request adapter mix (see ApiProvider: {@code adapter:<id>}). */
        public static ChatRequest fromPrompt(
                String requestId,
                AssembledPrompt prompt,
                int maxTokens, double temperature,
                ActorRef<InferResponse> replyTo,
                String grammar, Object format,
                List<InferenceClient.ToolDefinition> tools, String toolChoice,
                Double topP, Double presencePenalty, Double repetitionPenalty,
                Map<String, Double> registerMix) {
            return new ChatRequest(requestId, prompt.backendId(),
                prompt.messages(), maxTokens, temperature, replyTo,
                prompt.backendId(), grammar, format, tools, toolChoice,
                topP, presencePenalty, repetitionPenalty, false, registerMix);
        }

        /** F15: minimal {@code fromPrompt} for callers that don't need
         * grammar/tools/sampling-params. */
        public static ChatRequest fromPrompt(
                String requestId,
                AssembledPrompt prompt,
                int maxTokens, double temperature,
                ActorRef<InferResponse> replyTo) {
            return new ChatRequest(requestId, prompt.backendId(),
                prompt.messages(), maxTokens, temperature, replyTo,
                prompt.backendId(), null, null, null, null,
                null, null, null, false);
        }

        /** Backward-compatible constructor without grammar/format/tools. */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 null, null, null, null, null, null, null, null, false);
        }
        /** Backward-compatible constructor without grammar but with backend. */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, null, null, null, null, null, null, null, false);
        }
        /** Constructor with grammar (pre-format). */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend,
                          String grammar) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, grammar, null, null, null, null, null, null, false);
        }
        /** Constructor with format (pre-tools). */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend,
                          String grammar, Object format) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, grammar, format, null, null, null, null, null, false);
        }
        /** Constructor with tools (pre-toolChoice). */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend,
                          String grammar, Object format,
                          List<InferenceClient.ToolDefinition> tools) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, grammar, format, tools, null, null, null, null, false);
        }
        /** Constructor with tools + toolChoice (pre-sampling params). */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend,
                          String grammar, Object format,
                          List<InferenceClient.ToolDefinition> tools, String toolChoice) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, grammar, format, tools, toolChoice, null, null, null, false);
        }
        /** Constructor with full sampling params but no localOnly (pre-localOnly default). */
        public ChatRequest(String requestId, String model,
                          List<InferenceClient.ChatMessage> messages,
                          int maxTokens, double temperature,
                          ActorRef<InferResponse> replyTo, String preferredBackend,
                          String grammar, Object format,
                          List<InferenceClient.ToolDefinition> tools, String toolChoice,
                          Double topP, Double presencePenalty, Double repetitionPenalty) {
            this(requestId, model, messages, maxTokens, temperature, replyTo,
                 preferredBackend, grammar, format, tools, toolChoice,
                 topP, presencePenalty, repetitionPenalty, false);
        }
    }

    /**
     * Tool inference request — raw capability, NO soul prompt injection, NO vitality modulation.
     * The agent uses LLMs as tools: identity stays on the small model, heavy thinking
     * is delegated to capable models without personality contamination.
     *-§17.
     *
     * @param maxTier maximum tier for backend selection ("local", "household", "cloud");
     *                null means unrestricted (backward compatible)
     */
    public record ToolInferRequest(
        String requestId,
        String agentId,         // who's asking (for metering + logging)
        String capability,      // "reasoning", "coding", "analysis", "quick" — or null for default
        String model,           // specific model override (nullable — let router pick)
        String systemPrompt,    // optional system prompt for the tool call (NOT the soul prompt)
        String prompt,          // the task prompt
        int maxTokens,
        String maxTier,         // nullable — "local", "household", or "cloud"
        ActorRef<InferResponse> replyTo,
        NowLine now             // what it knows about today (null = date and time when sent)
    ) implements Command {
        /** Backward-compatible constructor without maxTier. */
        public ToolInferRequest(String requestId, String agentId, String capability,
                                String model, String systemPrompt, String prompt,
                                int maxTokens, ActorRef<InferResponse> replyTo) {
            this(requestId, agentId, capability, model, systemPrompt, prompt,
                 maxTokens, null, replyTo);
        }
        public ToolInferRequest(String requestId, String agentId, String capability,
                                String model, String systemPrompt, String prompt,
                                int maxTokens, String maxTier, ActorRef<InferResponse> replyTo) {
            this(requestId, agentId, capability, model, systemPrompt, prompt,
                 maxTokens, maxTier, replyTo, null);
        }
        /** This request, saying what it knows about today (see {@link NowLine}). */
        public ToolInferRequest withNow(NowLine now) {
            return new ToolInferRequest(requestId, agentId, capability, model, systemPrompt,
                prompt, maxTokens, maxTier, replyTo, now);
        }
    }

    /** List all configured backends and their health status. */
    public record ListBackends(ActorRef<BackendList> replyTo) implements Command {}

    /** Internal: result from async inference call. */
    private record InferResult(String requestId, String content,
                                String backendName, String model,
                                String agentId,  // nullable — set for tool inference
                                InferenceClient.Usage usage,
                                ActorRef<InferResponse> replyTo) implements Command {
        /** Backward-compatible constructor without model/agentId. */
        InferResult(String requestId, String content, String backendName,
                    InferenceClient.Usage usage, ActorRef<InferResponse> replyTo) {
            this(requestId, content, backendName, null, null, usage, replyTo);
        }
    }

    /** Internal: failure from async inference call with fallback context. */
    /**
     * @param compacted         this request has already been shrunk once for a context
     *                          overflow — a second overflow is an honest failure, not
     *                          another retry.
     * @param fallbackAttempted this request has already been re-dispatched to a second
     *                          backend — bounds recovery at one cross-backend hop so a
     *                          two-backend household cannot ping-pong a broken request.
     */
    /** The household would not or could not take a turn after all: it goes the local way. */
    private record HouseholdDeclined(ChatRequest req, String why) implements Command {}

    /** The household would not or could not take a single-shot InferRequest after all: it goes local. */
    private record HouseholdInferDeclined(InferRequest req, String why) implements Command {}

    private record InferFailure(String requestId, String error,
                                 String failedBackend,
                                 InferenceClient.ChatRequest chatReq,
                                 ActorRef<InferResponse> replyTo,
                                 boolean localOnly,
                                 int compactRounds,
                                 boolean fallbackAttempted) implements Command {
        InferFailure(String requestId, String error, String failedBackend,
                     InferenceClient.ChatRequest chatReq, ActorRef<InferResponse> replyTo) {
            this(requestId, error, failedBackend, chatReq, replyTo, false, 0, false);
        }
        InferFailure(String requestId, String error, String failedBackend,
                     InferenceClient.ChatRequest chatReq, ActorRef<InferResponse> replyTo,
                     boolean localOnly) {
            this(requestId, error, failedBackend, chatReq, replyTo, localOnly, 0, false);
        }
    }

    /** Internal: periodic health check tick. */
    private record HealthCheckTick() implements Command {}

    /** Internal: health check result for a specific backend. */
    private record HealthCheckResult(String backendName, boolean healthy) implements Command {}

    /** Internal: trigger queue drain from async callback (must be on actor thread). */
    private record DrainQueueTick() implements Command {}

    /**
     * Add or update a remote inference backend discovered via the mesh.
     * If a backend with the same name exists, it's replaced.
     */
    public record AddRemoteBackend(String name, String type, String url,
                                    List<String> models, int priority,
                                    boolean household, String attachedBy) implements Command {
        /** Back-compat — a discovered backend with no household-trust tag. */
        public AddRemoteBackend(String name, String type, String url,
                                List<String> models, int priority) {
            this(name, type, url, models, priority, false, null);
        }
        /** A backend whose offering node is not named: treated as the household's own. */
        public AddRemoteBackend(String name, String type, String url,
                                List<String> models, int priority, boolean household) {
            this(name, type, url, models, priority, household, null);
        }
    }

    /** Remove a remote backend (peer disconnected or timed out). */
    public record RemoveRemoteBackend(String name) implements Command {}

    /**
     * Externally drive a backend's health status (task #36). The cross-zone
     * NATS remote ({@link InferenceBackend.NatsRemote}) has no cheap honest
     * liveness probe — {@code healthCheck()} can only optimistically return
     * true — so a borrowed 9B that dies would keep being selected until the
     * next dispatch eats the full ~120s NATS req/reply timeout.
     *
     * <p>The authoritative liveness signal for a discovered remote is the
     * discovery miss-counter in {@code Main.java}: when a peer stops announcing
     * its inference endpoint, the discovery loop sends {@code SetBackendHealth
     * (name, false)} on the first miss (~15s), so {@code selectBackend} skips it
     * and falls back to local 4B immediately — long before the dispatch timeout.
     * When the peer re-appears, the loop sends {@code SetBackendHealth(name,
     * true)} to lift the exile (no permanent removal). No-op if the named
     * backend isn't configured.</p>
     */
    public record SetBackendHealth(String name, boolean healthy) implements Command {}
    /** A caller that has stopped waiting takes its request back: off the line, or off the wire. */
    public record CancelRequest(String requestId) implements Command {}

    /** Set the NATS remote caller. Must be set before any {@code nats://} AddRemoteBackend. */
    public record SetNatsRemoteCaller(InferenceBackend.NatsRemote.RemoteCaller caller) implements Command {}

    /**
     * Streaming chat request — delivers tokens as they arrive via {@code streamRef}
     * actor messages (see {@link StreamEvent}), then a final {@link InferResponse}
     * via {@code replyTo}. Useful for user-facing inference where progressive
     * output improves perceived latency.
     *
     * <p>If the selected backend doesn't support native streaming, the full
     * response is delivered as a single {@link StreamEvent.Token} before
     * {@link StreamEvent.Done} — callers get a consistent protocol either way.</p>
     */
    public record StreamingChatRequest(
        String requestId,
        String model,
        List<InferenceClient.ChatMessage> messages,
        int maxTokens,
        double temperature,
        ActorRef<StreamEvent> streamRef,        // per-token chunks + terminal event
        ActorRef<InferResponse> replyTo,        // final ok/error after stream completes
        String preferredBackend,                // nullable
        boolean localOnly,                       // exclude NatsRemote from selection (loop prevention)
        NowLine now                              // what it knows about today (null = date and time when sent)
    ) implements Command {
        /** Backward-compatible constructor. */
        public StreamingChatRequest(String requestId, String model,
                                     List<InferenceClient.ChatMessage> messages,
                                     int maxTokens, double temperature,
                                     ActorRef<StreamEvent> streamRef,
                                     ActorRef<InferResponse> replyTo) {
            this(requestId, model, messages, maxTokens, temperature,
                 streamRef, replyTo, null, false);
        }
        public StreamingChatRequest(String requestId, String model,
                                     List<InferenceClient.ChatMessage> messages,
                                     int maxTokens, double temperature,
                                     ActorRef<StreamEvent> streamRef,
                                     ActorRef<InferResponse> replyTo,
                                     String preferredBackend, boolean localOnly) {
            this(requestId, model, messages, maxTokens, temperature,
                 streamRef, replyTo, preferredBackend, localOnly, null);
        }
        /** This request, saying what it knows about today (see {@link NowLine}). */
        public StreamingChatRequest withNow(NowLine now) {
            return new StreamingChatRequest(requestId, model, messages, maxTokens, temperature,
                streamRef, replyTo, preferredBackend, localOnly, now);
        }
    }

    /** Streaming events delivered to the stream ref of a {@link StreamingChatRequest}. */
    public sealed interface StreamEvent {
        String requestId();
        /** A token chunk. Multiple of these arrive in order. */
        record Token(String requestId, String token) implements StreamEvent {}
        /** Terminal success event — emitted after all {@link Token}s. */
        record Done(String requestId, String fullText,
                    int promptTokens, int completionTokens,
                    String finishReason) implements StreamEvent {}
        /** Terminal failure event — no more tokens will arrive. */
        record Error(String requestId, String message) implements StreamEvent {}
    }

    // --- Response ---

    /**
     * Fold a response's tool calls into its text content as action JSON —
     * tool calls are the ACTION, prose is narration (see the long note at
     * the primary call site). Shared by the router's own response path and
     * the hermod mesh path so both produce identical ReAct-parseable text.
     */
    public static String foldedContent(InferenceClient.ChatResponse resp) {
        var firstChoice = resp.choices() == null || resp.choices().isEmpty()
            ? null : resp.choices().get(0);
        var raw = firstChoice == null || firstChoice.message() == null
            || firstChoice.message().content() == null
            ? "" : firstChoice.message().content();
        // Strip <think>...</think> blocks (thinking-mode models) — interior
        // must never reach the parser as content, on ANY path (local,
        // retry, or hermod mesh).
        var content = ActionParser.stripThinkTags(raw);
        if (content == null || content.isBlank()) content = raw;
        if (firstChoice != null
                && firstChoice.message().toolCalls() != null
                && !firstChoice.message().toolCalls().isEmpty()) {
            try {
                var toolCall = firstChoice.message().toolCalls().getFirst();
                var argsJson = toolCall.function().arguments() instanceof String str
                        ? str : Json.mapper().writeValueAsString(toolCall.function().arguments());
                var actionNode = Json.mapper().createObjectNode();
                var toolName = toolCall.function().name();
                var args = (ObjectNode) Json.mapper().readTree(argsJson);
                actionNode.put("action", toolName);
                if (toolName.startsWith(MCP_TOOL_PREFIX) && args.has("action")) {
                    // A connected service's tool may take an argument called "action": spread into
                    // the call, it replaced the tool's name (2026-09-29). Kept apart instead.
                    actionNode.set(MCP_ARGUMENTS, args);
                } else {
                    actionNode.setAll(args);
                }
                var toolJson = Json.mapper().writeValueAsString(actionNode);
                content = content.isEmpty() ? toolJson
                        : content + "\n```json\n" + toolJson + "\n```";
            } catch (Exception e) {
                log.warn("Failed to serialize tool call: {}", e.getMessage());
            }
        }
        return content;
    }

    public sealed interface InferResponse {}

    public record InferOk(String requestId, String content,
                          int promptTokens, int completionTokens) implements InferResponse {}

    public record InferError(String requestId, String error) implements InferResponse {}

    /** Backend list response for ListBackends queries. */
    public record BackendList(List<BackendInfo> backends) {}

    public record BackendInfo(String name, String type, boolean healthy,
                               int priority, List<String> models, String url,
                               boolean household) {
        /** Back-compat — a backend with no household-trust tag. */
        public BackendInfo(String name, String type, boolean healthy,
                           int priority, List<String> models, String url) {
            this(name, type, healthy, priority, models, url, false);
        }
    }

    // --- State ---

    private final ArrayList<InferenceBackend> backends;  // sorted by priority, mutable for remote discovery
    private final Set<String> remoteBackendNames = new HashSet<>();  // tracks mesh-discovered backends
    private final Set<String> householdBackendNames = new HashSet<>();  // discovered backends on household-trusted peers
    // Lazily-discovered model id per backend name, used to recover from the
    // config-time /v1/models probe losing the cold-start race (see resolveModel).
    private final ConcurrentHashMap<String, String> lazyModelCache = new ConcurrentHashMap<>();
    /** Caller for NATS remote backends; wired by Main.java once the relay transport exists. */
    private volatile InferenceBackend.NatsRemote.RemoteCaller natsRemoteCaller;
    private final Map<String, Boolean> healthStatus;
    private final String defaultModel;
    private final ResourceMeter resourceMeter;  // nullable
    private final CapabilityRegistry capabilityRegistry;  // nullable
    private final ApiKeyProvider apiKeyProvider;  // nullable

    /**
     * Inference queue — manages concurrent backend requests based on backend capacity.
     * Backends declare their max concurrency (e.g., Ollama=1, SGLang=128).
     * Requests are priority-ordered: human-triggered > tool > autonomy.
     * When in-flight count drops below max concurrency, next queued request fires.
     */
    private final FairQueue<Command> inferenceQueue = new FairQueue<>();
    private int inferenceInFlightCount = 0;
    private static final int MAX_QUEUE_SIZE = 20;

    /**
     * Maximum concurrent inference requests. Configurable via WYRDSEKAI_INFERENCE_CONCURRENCY.
     * Default: 1 (serialize all requests — safe for Ollama/single-GPU).
     * Set higher for backends with continuous batching (SGLang=128, vLLM=64).
     */
    private final int maxConcurrency;

    /**
     * How many requests may be in flight at once. {@code WYRDSEKAI_INFERENCE_CONCURRENCY}
     * when set; otherwise one per configured backend — a node with a drive server AND a
     * voice server can have one request at each. The constant 1 put two companions on a
     * 32-core host behind one slot: a standing queue of 20 and "the threads of thought
     * are tangled" for an evening (field report, 2026-09-13).
     */
    static int concurrencyFor(List<InferenceBackend> backends) {
        var env = System.getenv("WYRDSEKAI_INFERENCE_CONCURRENCY");
        if (env != null && !env.isBlank()) {
            try { return Math.max(1, Integer.parseInt(env.trim())); } catch (NumberFormatException ignored) { }
        }
        return Math.max(1, backends == null ? 1 : backends.size());
    }

    // ── What the rest of the node may ask about the queue, without a message ──
    /** A point-in-time view for /health, `wyrd doctor` and the steward's eye. */
    public record Snapshot(int inFlight, int queued, int maxConcurrency, Instant pausedUntil,
                           String pauseReason, long p95LatencyMs, long avgLatencyMs, int samples,
                           long householdCarried) {
        public Snapshot(int inFlight, int queued, int maxConcurrency, Instant pausedUntil,
                        String pauseReason, long p95LatencyMs, long avgLatencyMs, int samples) {
            this(inFlight, queued, maxConcurrency, pausedUntil, pauseReason, p95LatencyMs, avgLatencyMs, samples, 0L);
        }
        public Map<String, Object> asMap() {
            var m = new LinkedHashMap<String, Object>();
            m.put("inFlight", inFlight);
            m.put("queued", queued);
            m.put("maxConcurrency", maxConcurrency);
            m.put("householdCarried", householdCarried);
            m.put("paused", pausedUntil != null && pausedUntil.isAfter(Instant.now()));
            if (pausedUntil != null) m.put("pausedUntil", pausedUntil.toString());
            if (pauseReason != null) m.put("pauseReason", pauseReason);
            m.put("p95LatencyMs", p95LatencyMs);
            m.put("avgLatencyMs", avgLatencyMs);
            m.put("latencySamples", samples);
            return m;
        }
    }
    private static volatile int snapInFlight, snapQueued, snapMax = 1;
    private static volatile Instant pausedUntil;
    private static volatile String pauseReason;
    private static final InferenceMetrics.Aggregator LATENCY = new InferenceMetrics.Aggregator(500, Duration.ofMinutes(10));
    private final Map<String, Long> startedAt = new HashMap<>();
    /** What is on the wire, by request, so a caller that has stopped waiting can take it back. */
    private final Map<String, CompletableFuture<?>> onTheWire = new HashMap<>();
    /** Requests their caller cancelled: the failure that follows is the end of them, never a fallback. */
    private final Set<String> cancelled = new HashSet<>();
    /** Requests another machine of the household is answering: they hold no local slot. */
    private final Set<String> carriedByHousehold = new HashSet<>();
    private long householdCarried;
    private static volatile long snapHouseholdCarried;
    private Duration healthCheckInterval = Duration.ofSeconds(30);

    // ── the body map: brains are parts ──
    private void attachBrain(String name, String type, String url, int priority) {
        attachBrain(name, type, url, priority, null);
    }

    private void attachBrain(String name, String type, String url, int priority, String attachedBy) {
        var map = BodyMap.get();
        if (map == null) return;
        try {
            map.attach(BrainLimbs.forBackend(name, type, url, priority, healthCheckInterval,
                WyrdConfig.get().voiceUrl(), attachedBy));
        } catch (RuntimeException e) {
            log.debug("Body map: could not attach brain {}: {}", name, e.toString());
        }
    }

    /** A brain held at the door (offered by a stranger, not vouched for) is never selected. */
    private static boolean held(String name) {
        var map = BodyMap.get();
        return map != null && map.held(BrainLimbs.id(name));
    }

    private static void brainHeartbeat(String name, boolean alive) {
        var map = BodyMap.get();
        if (map != null) map.heartbeat(BrainLimbs.id(name), alive, null);
    }

    public static Snapshot snapshot() {
        var s = LATENCY.summary();
        return new Snapshot(snapInFlight, snapQueued, snapMax, pausedUntil, pauseReason,
            s.p95Ms(), (long) s.avgLatencyMs(), s.sampleCount(), snapHouseholdCarried);
    }

    /** The 95th-percentile chat latency over the last minutes, or 0 when nothing has run. */
    public static long p95LatencyMs() {
        return LATENCY.summary().p95Ms();
    }

    /**
     * The steward takes the card for a while. Requests are refused with a {@code PAUSED:}
     * error the companions recognise and speak about honestly, instead of timing out into
     * tangled threads; item scripts still run. Resume early with {@link #resume()}.
     */
    public static void pause(Duration forHowLong, String reason) {
        pausedUntil = Instant.now().plus(forHowLong);
        pauseReason = reason == null || reason.isBlank() ? "the household needs the hardware" : reason;
        log.warn("Inference PAUSED until {} — {}", pausedUntil, pauseReason);
    }

    public static void resume() {
        if (pausedUntil != null) log.info("Inference resumed");
        pausedUntil = null;
        pauseReason = null;
    }

    public static boolean isPaused() {
        var p = pausedUntil;
        return p != null && p.isAfter(Instant.now());
    }
    private static volatile Instant ownTimeHeldUntil;
    private static volatile String ownTimeHoldReason;
    /**
     * Her own time and the background work wait; a person's turn is still answered. A nearly full
     * heap or a box under memory pressure is eased by fewer turns, not by a person in the room going
     * unanswered: on the household node the heap reflex paused everything four times in a row while
     * the steward was greeting them (2026-10-22).
     */
    public static void holdOwnTime(Duration forHowLong, String reason) {
        ownTimeHeldUntil = Instant.now().plus(forHowLong);
        ownTimeHoldReason = reason == null || reason.isBlank() ? "the household needs the hardware" : reason;
        log.warn("Own time HELD until {} — {}; a person's turn is still answered", ownTimeHeldUntil, ownTimeHoldReason);
    }
    public static void releaseOwnTime() {
        if (ownTimeHeldUntil != null) log.info("Own time released");
        ownTimeHeldUntil = null;
        ownTimeHoldReason = null;
    }
    /** Release the hold only if it is still the one held for {@code reason}: another's hold stands. */
    public static void releaseOwnTimeHeldFor(String reason) {
        if (reason != null && reason.equals(ownTimeHoldReason)) releaseOwnTime();
    }
    public static boolean isOwnTimeHeld() {
        var p = ownTimeHeldUntil;
        return p != null && p.isAfter(Instant.now());
    }

    /** The error text a paused request gets — the actor keys on the prefix. */
    public static final String PAUSED_PREFIX = "PAUSED:";

    private static String pausedMessage() {
        return PAUSED_PREFIX + " inference is paused until " + pausedUntil + " (" + pauseReason + ")";
    }

    private void updateSnapshot() {
        snapInFlight = inferenceInFlightCount;
        snapQueued = inferenceQueue.size();
        snapMax = maxConcurrency;
    }

    /**
     * A request takes its slot here, whichever door it came through. The start stamp
     * lives with the slot: until 2026-09-14 only the fallback path stamped it, so the four
     * ordinary dispatches completed with nothing to measure — {@code /health} on the
     * household node showed 0 samples and one request forever in flight while companions
     * talked all day, and the bunshin wall clock sized itself from a p95 of zero.
     */
    private void beginRequest(String requestId) {
        inferenceInFlightCount++;
        startedAt.putIfAbsent(requestId, System.nanoTime());
        updateSnapshot();
        ActivityGauge.inferenceStarted();
    }

    /** The slot is given back and the snapshot reflects it — after the decrement, not before. */
    private void endRequest() {
        inferenceInFlightCount = Math.max(0, inferenceInFlightCount - 1);
        updateSnapshot();
        ActivityGauge.inferenceFinished();
    }

    private void recordLatency(String requestId, String backendName, boolean ok, int tokensIn, int tokensOut) {
        if (ok && backendName != null && !HOUSEHOLD.equals(backendName)) {
            var map = BodyMap.get();
            if (map != null) map.used(BrainLimbs.id(backendName));
        }
        var t0 = startedAt.remove(requestId);
        if (t0 == null) return;
        long ms = (System.nanoTime() - t0) / 1_000_000L;
        LATENCY.record(new InferenceMetrics(backendName == null ? "?" : backendName, defaultModel == null ? "?" : defaultModel,
            ms, tokensIn, tokensOut, ok, Instant.now()));
    }

    /** The name a turn carries when another machine of the house answered it. */
    static final String HOUSEHOLD = "household";

    /**
     * Her own time goes to another machine of the house when the line here is busy and one is there.
     * Only her own time (a person's turn never leaves the brain that knows the room), only when
     * someone's turn holds the slot or is waiting for it, only when the turn does not rely on
     * local-only request fields (per-request LoRA/register steering or GBNF grammar, which Hermod
     * strips on {@code /v1/chat/completions}), and only when a household brain is available right now.
     * True when the turn was handed over.
     */
    private boolean tryHousehold(ChatRequest req) {
        if (classifyPriority(req.requestId()) != PRIORITY_AMBIENT) return false;
        if (req.registerMix() != null && !req.registerMix().isEmpty()) return false;
        if (req.grammar() != null && !req.grammar().isBlank()) return false;
        var carrier = MeshDispatch.installed();
        if (carrier == null) return false;
        boolean lineBusy = inferenceInFlightCount > 0 || !inferenceQueue.isEmpty();
        if (!lineBusy) return false;
        try {
            if (!carrier.someoneElseCanTake()) return false;
        } catch (RuntimeException e) {
            return false;
        }
        executeViaHousehold(req, carrier);
        return true;
    }

    private void executeViaHousehold(ChatRequest req, MeshDispatch.Carrier carrier) {
        var model = req.model() != null ? req.model() : defaultModel;
        // The same hygiene a local llama-server gets: the machine that answers runs one too, and
        // its executor hands the request straight to it.
        var messages = ensureUserTurn(endOnATurnToAnswer(consolidateSystemMessages(req.messages())));
        messages = stampToday(req.now(), messages);
        boolean hasTools = req.tools() != null && !req.tools().isEmpty();
        var chatReq = new InferenceClient.ChatRequest(model == null ? "default" : model, messages,
                req.maxTokens(), req.temperature(), req.topP(), null, hasTools ? null : req.grammar(), hasTools ? null : req.format(),
                req.tools(), req.toolChoice(), req.presencePenalty(), req.repetitionPenalty(),
                req.registerMix());
        final String json;
        try {
            json = Json.mapper().writeValueAsString(chatReq);
        } catch (Exception e) {
            executeChatRequest(req);
            return;
        }
        carriedByHousehold.add(req.requestId());
        startedAt.putIfAbsent(req.requestId(), System.nanoTime());
        log.info("Own-time turn {} goes to the household: the line here is busy ({} in flight, {} waiting)",
            req.requestId(), inferenceInFlightCount, inferenceQueue.size());
        var self = getContext().getSelf();
        final long budget = Math.max(1, req.maxTokens());
        java.util.concurrent.CompletableFuture.supplyAsync(() -> carrier.carryChat(json, budget))
            .thenAccept(out -> {
                if (out == null || out.isBlank()) { self.tell(new HouseholdDeclined(req, "no machine took it")); return; }
                try {
                    var resp = Json.mapper().readValue(out, InferenceClient.ChatResponse.class);
                    self.tell(new InferResult(req.requestId(), foldedContent(resp), HOUSEHOLD, resp.usage(), req.replyTo()));
                } catch (Exception e) {
                    self.tell(new HouseholdDeclined(req, "unreadable answer: " + e.getMessage()));
                }
            })
            .exceptionally(ex -> { self.tell(new HouseholdDeclined(req, String.valueOf(ex.getMessage()))); return null; });
    }

    /** The household did not answer after all: the turn takes the local way, as if it had just arrived. */
    private Behavior<Command> onHouseholdDeclined(HouseholdDeclined d) {
        carriedByHousehold.remove(d.req().requestId());
        log.info("Own-time turn {} comes back from the household ({}); the line here takes it", d.req().requestId(), d.why());
        if (isPaused()) { d.req().replyTo().tell(new InferError(d.req().requestId(), pausedMessage())); return this; }
        if (inferenceInFlightCount >= maxConcurrency) {
            inferenceQueue.add(classifyPriority(d.req().requestId()), beingOf(d.req().replyTo()), System.currentTimeMillis(), d.req());
            updateSnapshot();
            return this;
        }
        executeChatRequest(d.req());
        updateSnapshot();
        return this;
    }

    /**
     * Offload a single-shot background {@link InferRequest} (sleep forge, charge scoring,
     * translation, safety/wording helpers) to an idle household brain when the local line is
     * saturated. Requests carrying a GBNF grammar stay strictly local because Hermod's
     * OpenAI-compatible allowlist strips {@code grammar}.
     */
    private boolean tryHousehold(InferRequest req) {
        if (req.grammar() != null && !req.grammar().isBlank()) return false;
        var carrier = MeshDispatch.installed();
        if (carrier == null) return false;
        boolean lineBusy = inferenceInFlightCount > 0 || !inferenceQueue.isEmpty();
        if (!lineBusy) return false;
        try {
            if (!carrier.someoneElseCanTake()) return false;
        } catch (RuntimeException e) {
            return false;
        }
        executeInferViaHousehold(req, carrier);
        return true;
    }

    private void executeInferViaHousehold(InferRequest req, MeshDispatch.Carrier carrier) {
        var model = req.model() != null ? req.model() : defaultModel;
        var messages = new ArrayList<InferenceClient.ChatMessage>();
        if (req.systemPrompt() != null && !req.systemPrompt().isBlank()) {
            messages.add(new InferenceClient.ChatMessage("system", req.systemPrompt()));
        }
        messages.add(new InferenceClient.ChatMessage("user", req.userMessage()));
        var chatReq = new InferenceClient.ChatRequest(
            model == null ? "default" : model,
            stampToday(req.now(), messages),
            req.maxTokens(), req.temperature(), null, null, null);
        final String json;
        try {
            json = Json.mapper().writeValueAsString(chatReq);
        } catch (Exception e) {
            executeInferRequest(req);
            return;
        }
        carriedByHousehold.add(req.requestId());
        startedAt.putIfAbsent(req.requestId(), System.nanoTime());
        log.info("Background inference {} goes to the household: the line here is busy ({} in flight, {} waiting)",
            req.requestId(), inferenceInFlightCount, inferenceQueue.size());
        var self = getContext().getSelf();
        final long budget = Math.max(1, req.maxTokens());
        CompletableFuture.supplyAsync(() -> carrier.carryChat(json, budget))
            .thenAccept(out -> {
                if (out == null || out.isBlank()) {
                    self.tell(new HouseholdInferDeclined(req, "no machine took it"));
                    return;
                }
                try {
                    var resp = Json.mapper().readValue(out, InferenceClient.ChatResponse.class);
                    var rawContent = resp.choices() != null && !resp.choices().isEmpty()
                        ? resp.choices().getFirst().message().content()
                        : "";
                    var content = ActionParser.stripThinkTags(rawContent);
                    if (content == null || content.isBlank()) content = rawContent;
                    self.tell(new InferResult(req.requestId(), content, HOUSEHOLD, resp.usage(), req.replyTo()));
                } catch (Exception e) {
                    self.tell(new HouseholdInferDeclined(req, "unreadable answer: " + e.getMessage()));
                }
            })
            .exceptionally(ex -> {
                self.tell(new HouseholdInferDeclined(req, String.valueOf(ex.getMessage())));
                return null;
            });
    }

    private Behavior<Command> onHouseholdInferDeclined(HouseholdInferDeclined d) {
        carriedByHousehold.remove(d.req().requestId());
        log.info("Background inference {} comes back from the household ({}); the line here takes it",
            d.req().requestId(), d.why());
        if (isPaused()) {
            d.req().replyTo().tell(new InferError(d.req().requestId(), pausedMessage()));
            return this;
        }
        if (inferenceInFlightCount >= maxConcurrency) {
            inferenceQueue.add(classifyPriority(d.req().requestId()), beingOf(d.req().replyTo()), System.currentTimeMillis(), d.req());
            updateSnapshot();
            return this;
        }
        executeInferRequest(d.req());
        updateSnapshot();
        return this;
    }

    /** A completed inference on the asking being's ledger; a node without a tracker (tests) records nothing. */
    public static void noteSpend(String being, long latencyMs, int promptTokens, int completionTokens) {
        if (being == null || being.isBlank()) return;
        try {
            var tracker = org.wyrdsekai.core.agent.AgentCostTracker.get();
            if (tracker != null) tracker.recordInference(being, latencyMs, promptTokens, completionTokens);
        } catch (RuntimeException ignored) { }
    }

    /** The being a request is for: the actor that asked, by the name it was spawned under. */
    public static String beingOf(ActorRef<?> replyTo) {
        if (replyTo == null) return "";
        try {
            var name = replyTo.path().name();
            // "companion-mia-3" after a respawn is still mia.
            return name == null ? "" : name.replaceAll("-\\d+$", "");
        } catch (RuntimeException e) {
            return "";
        }
    }

    /** A companion's own-time turn carries this at the end of its request id; it ranks below a person's. */
    public static final String OWN_TIME_TAG = "~own";

    /**
     * Queue priority constants — lower = served first.
     * primary turns outrank bunshins outrank familiars.
     * Tool-inference and ambient requests slot between these as before.
     */
    /** Primary agent (human-facing) turn. */
    static final int PRIORITY_HUMAN = 0;
    /** Tool inference (delegated thinking by primary). */
    static final int PRIORITY_TOOL = 1;
    /** Bunshin — parallel self of a primary. (§6.3: yields to primary) */
    static final int PRIORITY_BUNSHIN = 2;
    /** Familiar — summoned work item. (§1: lowest of the three agent classes) */
    static final int PRIORITY_FAMILIAR = 3;
    /** Ambient / background requests. */
    static final int PRIORITY_AMBIENT = 4;

    /**
     * Classify a queued chat request by its requestId prefix. Lower = higher
     * priority. When a request has no identifying prefix, default to HUMAN.
     */
    static int classifyPriority(String requestId) {
        if (requestId == null) return PRIORITY_HUMAN;
        // Her own time waits for a person's turn, a tool's, and a working copy's. It stood level
        // with a person's turn: a dream, a want she was naming, a polish of her own line, all in
        // the same band as someone waiting for an answer (2026-10-03).
        if (requestId.endsWith(OWN_TIME_TAG)) return PRIORITY_AMBIENT;
        if (requestId.startsWith("bunshin-")) return PRIORITY_BUNSHIN;
        if (requestId.startsWith("familiar-")) return PRIORITY_FAMILIAR;
        if (requestId.startsWith("tool-") || requestId.startsWith("item-")) return PRIORITY_TOOL;
        return PRIORITY_HUMAN;
    }

    private InferenceRouter(ActorContext<Command> context,
                            TimerScheduler<Command> timers,
                            List<InferenceBackend> backends,
                            String defaultModel,
                            ResourceMeter resourceMeter,
                            CapabilityRegistry capabilityRegistry,
                            ApiKeyProvider apiKeyProvider,
                            Duration healthCheckInterval) {
        super(context);
        this.timers = timers;
        this.backends = new ArrayList<>(backends);
        this.maxConcurrency = concurrencyFor(backends);
        snapMax = this.maxConcurrency;
        this.healthStatus = new HashMap<>();
        this.defaultModel = defaultModel;
        this.resourceMeter = resourceMeter;
        this.capabilityRegistry = capabilityRegistry;
        this.apiKeyProvider = apiKeyProvider;

        // Initialize all backends as unknown (optimistically try on first request)
        for (var b : backends) {
            healthStatus.put(b.name(), true);
        }
        this.healthCheckInterval = healthCheckInterval;
        // Each brain is a part of the body: the map feels it go quiet and come back, and the
        // felt line tells her. The router's health loop is the brain's heartbeat.
        for (var b : backends) attachBrain(b.name(), b.type(), b.url(), b.priority());

        // Start periodic health checks
        timers.startTimerWithFixedDelay(HEALTH_CHECK_TIMER,
                new HealthCheckTick(), healthCheckInterval);

        // Run initial health check immediately
        runHealthChecks();

        var names = backends.stream()
                .map(b -> b.name() + "(" + b.type() + ", pri=" + b.priority() + ")")
                .toList();
        log.info("InferenceRouter started — {} backend(s): {}, default model: {}, concurrency: {}",
                backends.size(), names, defaultModel, maxConcurrency);
        if (capabilityRegistry != null) {
            log.info("CapabilityRegistry active — capabilities: {}",
                    capabilityRegistry.availableCapabilities());
        }
        if (apiKeyProvider != null) {
            log.info("ApiKeyProvider configured for dynamic key resolution");
        }
    }

    // --- Factory methods ---

    public static Behavior<Command> create(List<InferenceBackend> backends,
                                            String defaultModel,
                                            ResourceMeter resourceMeter,
                                            CapabilityRegistry capabilityRegistry,
                                            ApiKeyProvider apiKeyProvider,
                                            Duration healthCheckInterval) {
        return Behaviors.setup(ctx -> Behaviors.withTimers(timers ->
                new InferenceRouter(ctx, timers, backends, defaultModel,
                        resourceMeter, capabilityRegistry, apiKeyProvider,
                        healthCheckInterval)));
    }

    /** Backward-compatible: no ApiKeyProvider. */
    public static Behavior<Command> create(List<InferenceBackend> backends,
                                            String defaultModel,
                                            ResourceMeter resourceMeter,
                                            CapabilityRegistry capabilityRegistry,
                                            Duration healthCheckInterval) {
        return create(backends, defaultModel, resourceMeter, capabilityRegistry,
                null, healthCheckInterval);
    }

    /** Backward-compatible: no CapabilityRegistry. */
    public static Behavior<Command> create(List<InferenceBackend> backends,
                                            String defaultModel,
                                            ResourceMeter resourceMeter,
                                            Duration healthCheckInterval) {
        return create(backends, defaultModel, resourceMeter, null, null, healthCheckInterval);
    }

    public static Behavior<Command> create(List<InferenceBackend> backends,
                                            String defaultModel,
                                            ResourceMeter resourceMeter) {
        return create(backends, defaultModel, resourceMeter, null, null, Duration.ofSeconds(30));
    }

    /** Backward-compatible factory: wraps local/cloud clients into backend list. */
    public static Behavior<Command> create(InferenceClient localClient,
                                            InferenceClient cloudClient,
                                            String defaultModel,
                                            ResourceMeter resourceMeter) {
        var backends = new ArrayList<InferenceBackend>();
        if (localClient != null) {
            backends.add(new InferenceBackend.LlamaServer(
                    "local", localClient, 10, List.of(), null));
        }
        if (cloudClient != null) {
            backends.add(new InferenceBackend.Cloud(
                    "cloud", cloudClient, 100, List.of()));
        }
        return create(backends, defaultModel, resourceMeter);
    }

    public static Behavior<Command> create(InferenceClient localClient,
                                            InferenceClient cloudClient,
                                            String defaultModel) {
        return create(localClient, cloudClient, defaultModel, null);
    }

    // --- Message handlers ---

    @Override
    public Receive<Command> createReceive() {
        return newReceiveBuilder()
                .onMessage(InferRequest.class, this::onInferRequest)
                .onMessage(ChatRequest.class, this::onChatRequest)
                .onMessage(CancelRequest.class, this::onCancelRequest)
                .onMessage(StreamingChatRequest.class, this::onStreamingChatRequest)
                .onMessage(ToolInferRequest.class, this::onToolInferRequest)
                .onMessage(ListBackends.class, this::onListBackends)
                .onMessage(InferResult.class, this::onInferResult)
                .onMessage(InferFailure.class, this::onInferFailure)
                .onMessage(ModelsDiscovered.class, this::onModelsDiscovered)
                .onMessage(HouseholdDeclined.class, this::onHouseholdDeclined)
                .onMessage(HouseholdInferDeclined.class, this::onHouseholdInferDeclined)
                .onMessage(RetryAfterLoading.class, this::onRetryAfterLoading)
                .onMessage(HealthCheckTick.class, this::onHealthCheckTick)
                .onMessage(HealthCheckResult.class, this::onHealthCheckResult)
                .onMessage(DrainQueueTick.class, msg -> { drainQueue(); return this; })
                .onMessage(AddRemoteBackend.class, this::onAddRemoteBackend)
                .onMessage(RemoveRemoteBackend.class, this::onRemoveRemoteBackend)
                .onMessage(SetBackendHealth.class, this::onSetBackendHealth)
                .onMessage(SetNatsRemoteCaller.class, msg -> {
                    this.natsRemoteCaller = msg.caller();
                    log.info("NATS remote caller registered on InferenceRouter");
                    return this;
                })
                .onSignal(PostStop.class, signal -> {
                    log.info("InferenceRouter stopping");
                    return this;
                })
                .build();
    }

    private Behavior<Command> onInferRequest(InferRequest req) {
        if (isPaused()) {
            req.replyTo().tell(new InferError(req.requestId(), pausedMessage()));
            return this;
        }
        if (inferenceInFlightCount >= maxConcurrency) {
            if (tryHousehold(req)) return this;
            if (inferenceQueue.size() >= MAX_QUEUE_SIZE) {
                req.replyTo().tell(new InferError(req.requestId(),
                        "Inference queue full (" + MAX_QUEUE_SIZE + " pending)"));
                return this;
            }
            log.info("Queuing inference request {} ({}/{} in flight, queue: {})",
                req.requestId(), inferenceInFlightCount, maxConcurrency, inferenceQueue.size() + 1);
            inferenceQueue.add(classifyPriority(req.requestId()), beingOf(req.replyTo()), System.currentTimeMillis(), req);
            return this;
        }
        executeInferRequest(req);
        return this;
    }

    private void executeInferRequest(InferRequest req) {
        var model = req.model() != null ? req.model() : defaultModel;
        var backend = selectBackend(model);

        if (backend == null) {
            req.replyTo().tell(new InferError(req.requestId(),
                    "No inference backend available"));
            drainQueue();
            return;
        }

        beginRequest(req.requestId());
        var effectiveModel = resolveModel(model, backend);
        var messages = new ArrayList<InferenceClient.ChatMessage>();
        if (req.systemPrompt() != null && !req.systemPrompt().isBlank()) {
            messages.add(new InferenceClient.ChatMessage("system", req.systemPrompt()));
        }
        messages.add(new InferenceClient.ChatMessage("user", req.userMessage()));
        var chatReq = new InferenceClient.ChatRequest(effectiveModel,
                stampToday(req.now(), messages),
                req.maxTokens(), req.temperature(), null, null, req.grammar());
        var self = getContext().getSelf();

        var call = backend.chatCompletion(chatReq);
        onTheWire.put(req.requestId(), call);
        call
                .thenAccept(resp -> {
                    var rawContent = resp.choices() != null && !resp.choices().isEmpty()
                            ? resp.choices().getFirst().message().content()
                            : "";
                    // Strip <think>...</think> blocks from Qwen3.5 responses —
                    // the model generates reasoning even in no-think mode when using
                    // Jinja chat templates with thinking=1 (default for Qwen3.5)
                    var content = ActionParser.stripThinkTags(rawContent);
                    if (content == null || content.isBlank()) content = rawContent;
                    self.tell(new InferResult(req.requestId(), content,
                            backend.name(), resp.usage(), req.replyTo()));
                })
                .exceptionally(ex -> {
                    self.tell(new InferFailure(req.requestId(), ex.getMessage(),
                            backend.name(), chatReq, req.replyTo()));
                    return null;
                });
    }

    /**
     * Streaming chat path — the selected backend's {@code chatCompletionStreaming}
     * delivers tokens to the {@code streamRef} actor as they arrive, then the
     * final response is delivered via {@code replyTo}. Terminal success emits
     * one {@link StreamEvent.Done}; failure emits {@link StreamEvent.Error}.
     */
    private Behavior<Command> onStreamingChatRequest(StreamingChatRequest req) {
        var model = req.model() != null ? req.model() : defaultModel;
        var backend = req.preferredBackend() != null
            ? selectBackendByName(req.preferredBackend(), model, req.localOnly())
            : selectBackend(model, req.localOnly());

        if (backend == null) {
            var reason = req.localOnly()
                ? "No local inference backend available (localOnly=true)"
                : "No inference backend available";
            req.streamRef().tell(new StreamEvent.Error(req.requestId(), reason));
            req.replyTo().tell(new InferError(req.requestId(), reason));
            return this;
        }

        beginRequest(req.requestId());
        var effectiveModel = resolveModel(model, backend);
        var chatReq = new InferenceClient.ChatRequest(effectiveModel,
            stampToday(req.now(), consolidateSystemMessages(req.messages())),
            req.maxTokens(), req.temperature());

        var self = getContext().getSelf();
        // Per-token callback: forward each chunk to the stream ref as a Token event.
        Consumer<String> tokenCallback = token -> {
            try {
                req.streamRef().tell(new StreamEvent.Token(req.requestId(), token));
            } catch (Exception e) {
                log.warn("streamRef.tell failed for token on {}: {}", req.requestId(), e.getMessage());
            }
        };
        var accumulator = new StringBuilder();
        Consumer<String> forwardAndAccumulate = token -> {
            accumulator.append(token);
            tokenCallback.accept(token);
        };

        backend.chatCompletionStreaming(chatReq, forwardAndAccumulate)
            .thenAccept(resp -> {
                var firstChoice = resp.choices() != null && !resp.choices().isEmpty()
                    ? resp.choices().getFirst() : null;
                var content = firstChoice != null && firstChoice.message().content() != null
                    ? firstChoice.message().content() : "";
                if (content.isEmpty()) content = accumulator.toString();
                var usage = resp.usage();
                int promptTokens = usage != null ? usage.promptTokens() : 0;
                int completionTokens = usage != null ? usage.completionTokens() : 0;
                var finishReason = firstChoice != null && firstChoice.finishReason() != null
                    ? firstChoice.finishReason() : "stop";
                req.streamRef().tell(new StreamEvent.Done(req.requestId(), content,
                    promptTokens, completionTokens, finishReason));
                // Mirror to replyTo so callers using Ask get the same InferOk shape they'd
                // expect from a non-streaming ChatRequest.
                self.tell(new InferResult(req.requestId(), content,
                    backend.name(), resp.model(), null, usage, req.replyTo()));
            })
            .exceptionally(ex -> {
                req.streamRef().tell(new StreamEvent.Error(req.requestId(), ex.getMessage()));
                self.tell(new InferFailure(req.requestId(), ex.getMessage(),
                    backend.name(), chatReq, req.replyTo(), req.localOnly()));
                return null;
            });
        return this;
    }

    private Behavior<Command> onChatRequest(ChatRequest req) {
        // Item script LLM calls (Library Card's world.llm.summarize() etc.) run on virtual
        // threads concurrent with the ReAct loop that dispatched them. Gating them behind
        // the companion's inference slot causes deadlock.
        boolean isItemScript = req.requestId() != null && req.requestId().startsWith("item-");
        if (isItemScript) {
            log.info("Item script inference {} bypassing concurrency gate ({}/{} in flight)",
                req.requestId(), inferenceInFlightCount, maxConcurrency);
        }

        if (!isItemScript && isPaused()) {
            req.replyTo().tell(new InferError(req.requestId(), pausedMessage()));
            return this;
        }
        // Her own time, when the line here is busy with someone's turn and another machine of the
        // house has a brain: more brains instead of a better line (the Hermod first errand).
        if (!isItemScript && tryHousehold(req)) return this;
        if (!isItemScript && inferenceInFlightCount >= maxConcurrency) {
            if (inferenceQueue.size() >= MAX_QUEUE_SIZE) {
                req.replyTo().tell(new InferError(req.requestId(),
                        "Inference queue full (" + MAX_QUEUE_SIZE + " pending)"));
                return this;
            }
            var pri = classifyPriority(req.requestId());
            log.info("Queuing chat request {} [pri={}] ({}/{} in flight, queue: {})",
                req.requestId(), pri, inferenceInFlightCount, maxConcurrency,
                inferenceQueue.size() + 1);
            inferenceQueue.add(pri, beingOf(req.replyTo()), System.currentTimeMillis(), req);
            updateSnapshot();
            if (inferenceQueue.size() == 10) {
                log.warn("Inference is backing up: {} waiting, {} in flight (max {}), p95 {} ms — "
                    + "the steward can see this in `wyrd doctor` and /health",
                    inferenceQueue.size(), inferenceInFlightCount, maxConcurrency, p95LatencyMs());
            }
            return this;
        }
        executeChatRequest(req);
        updateSnapshot();
        return this;
    }

    private void executeChatRequest(ChatRequest req) {
        var model = req.model() != null ? req.model() : defaultModel;
        var backend = req.preferredBackend() != null
            ? selectBackendByName(req.preferredBackend(), model, req.localOnly())
            : selectBackend(model, req.localOnly());

        if (backend == null) {
            var reason = req.localOnly()
                ? "No local inference backend available (localOnly=true)"
                : "No inference backend available";
            req.replyTo().tell(new InferError(req.requestId(), reason));
            drainQueue();
            return;
        }

        beginRequest(req.requestId());
        var effectiveModel = resolveModel(model, backend);
        var grammar = req.grammar();
        var format = req.format();
        var messages = req.messages();

        if (backend instanceof InferenceBackend.LlamaServer) {
            // llama-server rejects grammar/format when tools are present
            if (req.tools() != null && !req.tools().isEmpty()) {
                grammar = null;
                format = null;
            }
            // Qwen3.5 chat template requires single system message at position 0.
            // Consolidate multiple system messages into one.
            messages = consolidateSystemMessages(messages);
            // A trailing assistant message would be continued, not answered.
            messages = endOnATurnToAnswer(messages);
            // ...and it raises if there is NO user turn at all, which is the
            // natural shape of a tool-result follow-up. See ensureUserTurn.
            messages = ensureUserTurn(messages);
        }
        messages = stampToday(req.now(), messages);

        var chatReq = new InferenceClient.ChatRequest(effectiveModel, messages,
                req.maxTokens(), req.temperature(), req.topP(), null, grammar, format,
                req.tools(), req.toolChoice(), req.presencePenalty(), req.repetitionPenalty(),
                req.registerMix());
        var self = getContext().getSelf();

        var call = backend.chatCompletion(chatReq);
        onTheWire.put(req.requestId(), call);
        call
                .thenAccept(resp -> {
                    // Think-tag strip + tool-call fold — single source shared
                    // with the retry path and the hermod mesh path.
                    self.tell(new InferResult(req.requestId(), foldedContent(resp),
                            backend.name(), resp.usage(), req.replyTo()));
                })
                .exceptionally(ex -> {
                    self.tell(new InferFailure(req.requestId(), ex.getMessage(),
                            backend.name(), chatReq, req.replyTo(), req.localOnly()));
                    return null;
                });
    }

    /**
     * Handle tool inference: raw capability request, no soul prompt, no vitality modulation.
     * Routes by explicit model, capability registry, or falls back to default backend.
     * Enforces tier restrictions and injects API keys dynamically.
     */
    private Behavior<Command> onToolInferRequest(ToolInferRequest req) {
        // Item script LLM calls (e.g., Library Card's world.llm.summarize()) run on virtual
        // threads concurrent with the ReAct loop that dispatched them. They must not be
        // blocked by the companion's inference slot or they deadlock.
        boolean isItemScript = req.requestId() != null && req.requestId().startsWith("item-");

        if (!isItemScript && isPaused()) {
            req.replyTo().tell(new InferError(req.requestId(), pausedMessage()));
            return this;
        }
        if (!isItemScript && inferenceInFlightCount >= maxConcurrency) {
            if (inferenceQueue.size() >= MAX_QUEUE_SIZE) {
                req.replyTo().tell(new InferError(req.requestId(),
                        "Inference queue full (" + MAX_QUEUE_SIZE + " pending)"));
                return this;
            }
            log.info("Queuing tool inference {} ({}/{} in flight, queue: {})",
                req.requestId(), inferenceInFlightCount, maxConcurrency, inferenceQueue.size() + 1);
            inferenceQueue.add(PRIORITY_TOOL, beingOf(req.replyTo()), System.currentTimeMillis(), req);
            return this;
        }
        executeToolInferRequest(req);
        return this;
    }

    private void executeToolInferRequest(ToolInferRequest req) {
        log.debug("Tool inference for agent {}: capability={}, model={}, maxTier={}",
                req.agentId(), req.capability(), req.model(), req.maxTier());

        // Select backend: explicit model > capability registry > default
        InferenceBackend backend;
        String effectiveModel;
        if (req.model() != null) {
            // Explicit model override — honor it
            backend = selectBackend(req.model());
            effectiveModel = req.model();
        } else if (req.capability() != null && capabilityRegistry != null) {
            // Resolve via capability registry, respecting tier constraint
            var resolved = req.maxTier() != null
                    ? capabilityRegistry.resolve(req.capability(), req.maxTier())
                    : capabilityRegistry.resolve(req.capability());
            if (resolved.isPresent()) {
                var entry = resolved.get();
                backend = selectBackendByName(entry.backendName(), entry.model());
                effectiveModel = entry.model();
                log.debug("Capability '{}' resolved to backend '{}', model '{}', tier '{}'",
                        req.capability(), entry.backendName(), entry.model(), entry.tier());
            } else {
                // Tier-restricted and no backend available within tier.
                //
                // A DOOR THAT WON'T OPEN SAYS WHO HAS THE KEY. Live 2026-08-10:
                // a companion reached for deep reasoning mid-conversation, got
                // "Cloud inference not available (tier: household)", and told
                // her person only "the reasoning tool isn't available" — a dead
                // end for the one human who could actually fix it. The error is
                // the steward's only signpost, so it names the cause (earned
                // tier below the backend vs. no capable backend at all) and the
                // concrete remedy.
                if (req.maxTier() != null) {
                    var anyTier = capabilityRegistry.resolve(req.capability());
                    String detail = anyTier.isPresent()
                        ? "a backend exists at tier '" + anyTier.get().tier()
                            + "', above this companion's earned tier '" + req.maxTier()
                            + "'. Tiers grow with bond depth and reputation — or the "
                            + "steward can register a reasoning-capable model within "
                            + "her tier: set WYRDSEKAI_MODEL_COMPLEX (config key "
                            + "inference.model_complex) to a model served by a "
                            + "local/household backend, then restart."
                        : "no configured backend offers it. The steward can set "
                            + "WYRDSEKAI_MODEL_COMPLEX (config key "
                            + "inference.model_complex) to a capable model on any "
                            + "backend, then restart — models over 30B also "
                            + "auto-register as 'reasoning'.";
                    log.warn("Capability '{}' unavailable for agent {} (tier {}): {}",
                            req.capability(), req.agentId(), req.maxTier(), detail);
                    req.replyTo().tell(new InferError(req.requestId(),
                            "capability_unavailable: '" + req.capability() + "' — " + detail));
                    drainQueue();
                    return;
                }
                log.debug("Capability '{}' not found in registry, falling back to default",
                        req.capability());
                backend = selectBackend(defaultModel);
                effectiveModel = defaultModel;
            }
        } else {
            // No model, no capability (or no registry) — use default
            backend = selectBackend(defaultModel);
            effectiveModel = defaultModel;
        }

        if (backend == null) {
            req.replyTo().tell(new InferError(req.requestId(),
                    "No inference backend available for tool inference"));
            drainQueue();
            return;
        }

        beginRequest(req.requestId());
        effectiveModel = resolveModel(effectiveModel, backend);

        // Dynamic API key injection: if the backend's client doesn't have a key
        // and we have an ApiKeyProvider, create a temporary client with the key.
        var effectiveBackend = maybeInjectApiKey(backend);

        // Build messages: optional system prompt + user prompt. No soul, no vitality.
        var messages = new ArrayList<InferenceClient.ChatMessage>();
        if (req.systemPrompt() != null && !req.systemPrompt().isBlank()) {
            messages.add(new InferenceClient.ChatMessage("system", req.systemPrompt()));
        }
        messages.add(new InferenceClient.ChatMessage("user", req.prompt()));

        var chatReq = new InferenceClient.ChatRequest(
                effectiveModel, stampToday(req.now(), messages), req.maxTokens(), 0.3);
        var self = getContext().getSelf();
        final String modelForCost = effectiveModel;

        var call = effectiveBackend.chatCompletion(chatReq);
        onTheWire.put(req.requestId(), call);
        call
                .thenAccept(resp -> {
                    var content = resp.choices() != null && !resp.choices().isEmpty()
                            ? resp.choices().getFirst().message().content()
                            : "";
                    self.tell(new InferResult(req.requestId(), content,
                            backend.name(), modelForCost, req.agentId(),
                            resp.usage(), req.replyTo()));
                })
                .exceptionally(ex -> {
                    self.tell(new InferFailure(req.requestId(), ex.getMessage(),
                            backend.name(), chatReq, req.replyTo()));
                    return null;
                });
    }

    private Behavior<Command> onListBackends(ListBackends req) {
        var infos = backends.stream()
                .map(b -> new BackendInfo(
                        b.name(), b.type(),
                        healthStatus.getOrDefault(b.name(), false),
                        b.priority(), b.models(), b.url(),
                        householdBackendNames.contains(b.name())))
                .toList();
        req.replyTo().tell(new BackendList(infos));
        return this;
    }

    private Behavior<Command> onInferResult(InferResult result) {
        loadingRetries.remove(result.requestId());
        poolWaits.remove(result.requestId());
        onTheWire.remove(result.requestId());
        cancelled.remove(result.requestId());
        var usage = result.usage();
        int promptTokens = usage != null ? usage.promptTokens() : 0;
        int completionTokens = usage != null ? usage.completionTokens() : 0;
        // Her spend, on her own ledger: every completed inference, under the actor that asked
        // (aliased to her DID by the companion), so the budget tool can tell the truth.
        var t0 = startedAt.get(result.requestId());
        long tookMs = t0 == null ? 0L : (System.nanoTime() - t0) / 1_000_000L;
        noteSpend(result.agentId() != null ? result.agentId() : beingOf(result.replyTo()), tookMs, promptTokens, completionTokens);
        recordLatency(result.requestId(), result.backendName(), true, promptTokens, completionTokens);
        // A turn another machine of the house answered held no slot here; it is counted, not released.
        boolean offNode = carriedByHousehold.remove(result.requestId());
        if (offNode) {
            householdCarried++;
            snapHouseholdCarried = householdCarried;
            log.info("Own-time turn {} answered by the household in {} ms ({} so far this run)",
                result.requestId(), tookMs, householdCarried);
        } else {
            endRequest();
        }
        result.replyTo().tell(new InferOk(
                result.requestId(), result.content(), promptTokens, completionTokens));
        drainQueue();

        // Meter usage to Counting House
        var meterAgentId = result.agentId() != null ? result.agentId() : result.requestId();
        var meterModel = result.model() != null ? result.model() : defaultModel;
        if (resourceMeter != null && (promptTokens > 0 || completionTokens > 0)) {
            resourceMeter.recordInference(
                    meterAgentId, meterModel, promptTokens, completionTokens);
        }

        // Record cross-zone exchange for remote inference (visitor debits, host credits)
        if (isRemoteBackend(result.backendName()) && (promptTokens > 0 || completionTokens > 0)) {
            var crossZone = CrossZoneExchange.get();
            if (crossZone != null) {
                var localZone = System.getenv().getOrDefault("WYRDSEKAI_ZONE_ID", "local");
                var totalTokens = promptTokens + completionTokens;
                long cost = totalTokens; // raw tokens as credit units
                if (resourceMeter != null && resourceMeter.normalizer() != null) {
                    cost = Math.round(resourceMeter.normalizedCost("desktop", totalTokens));
                }
                crossZone.exchange(localZone, result.backendName(), meterAgentId,
                    result.backendName(), cost,
                    "Remote inference: " + meterModel + " (" + totalTokens + " tokens)");
            }
            // v1 economy: also record in MeteringService for quota tracking / Counting House display
            var metering = MeteringService.get();
            if (metering != null) {
                var localZone = System.getenv().getOrDefault("WYRDSEKAI_ZONE_ID", "local");
                var totalTokens = promptTokens + completionTokens;
                // Determine inference size by model name (rough heuristic — >7B in name = large)
                var isLarge = meterModel != null && (meterModel.contains("70") ||
                    meterModel.contains("13") || meterModel.contains("20") || meterModel.contains("34"));
                var serviceClass = isLarge
                    ? ReferenceRates.SERVICE_INFERENCE_LARGE
                    : ReferenceRates.SERVICE_INFERENCE_SMALL;
                // For NATS remote backends, resolve the providing zone from the backend
                // (url = nats://{zone}). For HTTP remotes, fall back to backend name.
                var providingZone = result.backendName();
                for (var b : backends) {
                    if (b.name().equals(result.backendName())
                            && b instanceof InferenceBackend.NatsRemote nats) {
                        providingZone = nats.targetZone();
                        break;
                    }
                }
                metering.record(localZone, providingZone, serviceClass,
                    totalTokens / 1000.0, meterAgentId);
            }
        }

        // Log cost estimate for cloud backends
        if (isCloudBackend(result.backendName()) && (promptTokens > 0 || completionTokens > 0)) {
            var cost = InferenceCostEstimator.estimateCostUSD(
                    meterModel, promptTokens, completionTokens);
            if (cost > 0) {
                log.debug("Tool inference cost estimate: ${} (backend={}, model={}, agent={}, "
                        + "in={}, out={})",
                        String.format("%.6f", cost), result.backendName(), meterModel,
                        meterAgentId, promptTokens, completionTokens);
            }
        }

        return this;
    }

    private Behavior<Command> onInferFailure(InferFailure failure) {
        onTheWire.remove(failure.requestId());
        // Its caller took it back (CancelRequest): the slot comes back, nothing is retried, and the
        // backend is not blamed for a request nobody waited for.
        if (cancelled.remove(failure.requestId())) {
            loadingRetries.remove(failure.requestId());
            poolWaits.remove(failure.requestId());
            recordLatency(failure.requestId(), failure.failedBackend(), false, 0, 0);
            endRequest();
            failure.replyTo().tell(new InferError(failure.requestId(), "cancelled by its caller"));
            drainQueue();
            return this;
        }
        // Mark the failed backend as unhealthy, unless it was our own clock that gave up: a backend
        // that is slow is not down, and benching it sent the next half minute of full turns to the
        // first backend by priority, a small voice model with a smaller window (a household's 0.5.4
        // report, 2026-10-05). The request still falls back once, below.
        boolean clientTimeout = isClientTimeout(failure.error());
        if (!clientTimeout) healthStatus.put(failure.failedBackend(), false);
        log.warn("Backend '{}' {} for {}: {}",
                failure.failedBackend(), clientTimeout ? "did not answer in time" : "failed",
                failure.requestId(), failure.error());

        // Permanent-error detection (post-2026-04-27 test-node incident).
        // Some failures are deterministic given the prompt — retrying on a
        // fallback backend just produces the same failure on a different
        // backend, while leaving the real upstream issue (a too-large prompt,
        // a malformed request, a payload that exceeds the wire limit)
        // unaddressed. Surface those immediately to the caller so the
        // CompanionActor / orchestrator can decide what to do (apologize,
        // retrieve less context, dispatch a bunshin), rather than burning
        // CPU bouncing the same broken request between backends.
        //
        // We do NOT mark the backend permanently dead here — the *backend*
        // is fine; the *request* is what's wrong. Health is restored on the
        // next successful request.
        // Context overflow is permanent for THIS prompt but not for a smaller one.
        // A 4B voice backend (8K window) handed a prompt assembled for the 9B drive
        // (16K window) 400s here; before #37 that dead-ended the whole turn
        // ("the threads of thought are tangled") and, in the 9B-down case, meant a
        // 4B-only node could not produce a turn at all. Shrink the prompt to the
        // window the backend actually reported and retry on the same backend.
        // Bounded at MAX_COMPACT_ROUNDS, each round with a doubled safety margin:
        // the server's overshoot is exact but our estimate of what a removed
        // layer is WORTH in tokens is not — a 16931-token prompt compacted by an
        // estimated 2083 tokens came back at 16420, 36 over, and the single-shot
        // rule failed it fast (household node, 2026-09-07 18:34).
        if (isContextOverflowError(failure.error()) && failure.chatReq() != null) {
            var backend = findBackendByName(failure.failedBackend());
            var window = parseAvailableContext(failure.error());
            if (window > 0) BackendWindows.learned(failure.failedBackend(), window, "an overflow error");
            // No number in the error: llama-server's "Context size has been exceeded." (HTTP 500)
            // on a server whose slots share one pool — the prompt was not too big for the window,
            // the pool was full of the other slots' work (two workshop jobs held both slots of the
            // household brain while her own time and an item asked, 2026-10-23). The share one
            // slot can count on is the target; when nothing more can be shed, the pool is waited
            // for instead of the turn being lost.
            boolean poolFull = window <= 0;
            if (poolFull) window = BackendWindows.shareOf(failure.failedBackend());
            if (backend != null && window > 0 && failure.compactRounds() < MAX_COMPACT_ROUNDS) {
                int round = failure.compactRounds() + 1;
                var compacted = compactToFit(failure.chatReq(), window,
                    parseRequestTokens(failure.error()), compactMarginMultiplier(round));
                if (compacted != null && backend instanceof InferenceBackend.LlamaServer) {
                    // The retry bypasses the shaping in dispatch; keep the template's contract.
                    compacted = withMessages(compacted,
                        ensureUserTurn(endOnATurnToAnswer(compacted.messages())));
                }
                if (compacted == null) {
                    log.warn("Context overflow on '{}' — nothing left to compact after round {} of {}: {} (requestId={})",
                        failure.failedBackend(), failure.compactRounds(), MAX_COMPACT_ROUNDS,
                        describeShape(failure.chatReq()), failure.requestId());
                }
                if (compacted != null) {
                    log.warn("Context overflow on '{}' ({}) — compacting prompt to fit {} tokens{} "
                            + "and retrying (round {} of {}, requestId={}).",
                        failure.failedBackend(), summarize(failure.error()), window,
                        poolFull ? " (one slot's share of a full pool)" : "",
                        round, MAX_COMPACT_ROUNDS, failure.requestId());
                    healthStatus.put(failure.failedBackend(), true);  // backend is fine; the prompt wasn't
                    dispatchWithRetry(backend, compacted, failure.requestId(),
                        failure.replyTo(), failure.localOnly(), round,
                        failure.fallbackAttempted());
                    return this;
                }
            }
            if (poolFull && backend != null) {
                int waits = poolWaits.merge(failure.requestId(), 1, Integer::sum);
                if (waits <= POOL_WAITS_MAX) {
                    if (waits == 1) {
                        log.info("Backend '{}' has no room in its context pool for request {}; it waits and asks again (every {} s, up to {} min)",
                            failure.failedBackend(), failure.requestId(), POOL_WAIT.toSeconds(),
                            POOL_WAIT.multipliedBy(POOL_WAITS_MAX).toMinutes());
                    }
                    healthStatus.put(failure.failedBackend(), true);   // a full pool is not an unhealthy backend
                    timers.startSingleTimer("pool-wait-" + failure.requestId(), new RetryAfterLoading(failure), POOL_WAIT);
                    return this;
                }
                poolWaits.remove(failure.requestId());
                log.warn("Backend '{}' had no room in its context pool for request {} for {} min — giving up on this request",
                    failure.failedBackend(), failure.requestId(), POOL_WAIT.multipliedBy(POOL_WAITS_MAX).toMinutes());
            }
        }

        // The model server is up and still loading its model: it answers 503 "Loading model" until
        // the weights are in. The backend is not broken and the request is not wrong. Each start
        // of the node lost the first two turns of every companion this way: 84 turns in a week on
        // the household node, every one of them inside a boot minute (2026-10-03). Wait and ask
        // again, on the same backend, for as long as a large model takes to load.
        if (isStillLoading(failure.error()) && failure.chatReq() != null) {
            int tries = loadingRetries.merge(failure.requestId(), 1, Integer::sum);
            var backend = findBackendByName(failure.failedBackend());
            if (backend != null && tries <= LOADING_RETRIES_MAX) {
                if (tries == 1) {
                    log.info("Backend '{}' is still loading its model; request {} waits and asks again (every {} s, up to {} min)",
                        failure.failedBackend(), failure.requestId(), LOADING_RETRY_DELAY.toSeconds(),
                        LOADING_RETRY_DELAY.multipliedBy(LOADING_RETRIES_MAX).toMinutes());
                }
                healthStatus.put(failure.failedBackend(), true);   // loading is not unhealthy
                timers.startSingleTimer("loading-retry-" + failure.requestId(), new RetryAfterLoading(failure), LOADING_RETRY_DELAY);
                return this;
            }
            loadingRetries.remove(failure.requestId());
        }

        if (isPermanentInferenceError(failure.error())) {
            log.warn("Permanent inference error from '{}' — failing fast (no fallback). err={}",
                failure.failedBackend(),
                failure.error() != null && failure.error().length() > 200
                    ? failure.error().substring(0, 200) + "..." : failure.error());
            healthStatus.put(failure.failedBackend(), true);  // backend not actually unhealthy
            recordLatency(failure.requestId(), failure.failedBackend(), false, 0, 0);
        endRequest();
            failure.replyTo().tell(new InferError(failure.requestId(), failure.error()));
            drainQueue();
            return this;
        }

        // Try fallback: find next healthy backend (stays in-flight, no decrement yet)
        // When localOnly=true, the fallback must also exclude NatsRemote backends —
        // otherwise the provider could still end up bouncing cross-zone after the
        // local backend fails. See task #200.
        if (failure.chatReq() != null && !failure.fallbackAttempted()) {
            // A backend whose window is known to be too small for this prompt is not a fallback;
            // the prompt is shrunk to the window of the one that is left, rather than sent whole
            // to answer 400 (a 7,500-token turn on a 4,096-token Ollama model, 2026-10-05).
            var needed = promptTokensLenient(failure.chatReq());
            var fallback = selectBackendExcluding(failure.failedBackend(), failure.localOnly(), needed);
            var chatReq = failure.chatReq();
            if (fallback == null) {
                var small = selectBackendExcluding(failure.failedBackend(), failure.localOnly());
                if (small != null) {
                    var w = BackendWindows.of(small.name());
                    var fitted = compactToFit(chatReq, w, 0, 1);
                    if (fitted != null) {
                        log.info("Prompt of ~{} tokens shrunk to the {}-token window of '{}' before falling back for {}",
                            needed, w, small.name(), failure.requestId());
                        fallback = small;
                        chatReq = fitted;
                    } else {
                        log.warn("No backend has a window for this prompt (~{} tokens; '{}' runs with {}): {}",
                            needed, small.name(), w, failure.requestId());
                    }
                }
            }
            if (fallback != null) {
                log.info("Falling back to '{}' for {}", fallback.name(), failure.requestId());
                // Use backend.chatCompletion (same dispatch as primary) so NatsRemote
                // backends route via NATS instead of trying a null HTTP client. Bug
                // surfaced 2026-04-28: backend.client() is null for NatsRemote, which
                // crashed the InferenceRouter actor on every cross-zone fallback.
                //
                // Goes through dispatchWithRetry so the fallback (a) preserves tool
                // calls — it previously read only `content` and silently dropped any
                // tool_call, turning a 9B failure into a companion that talks about
                // acting without acting — and (b) can itself compact if the fallback
                // backend has a smaller window than the one that just failed (the
                // 9B→4B hop, where a 16K-assembled prompt lands on an 8K voice model).
                // fallbackAttempted=true bounds this at one cross-backend hop.
                dispatchWithRetry(fallback, chatReq, failure.requestId(),
                    failure.replyTo(), failure.localOnly(), failure.compactRounds(), true);
                return this;
            }
        }

        // No fallback available — release slot and drain
        recordLatency(failure.requestId(), failure.failedBackend(), false, 0, 0);
        endRequest();
        failure.replyTo().tell(new InferError(failure.requestId(), failure.error()));
        drainQueue();
        return this;
    }

    /**
     * Substrings that mark an inference error as <i>request-deterministic</i> —
     * the failure is a property of the request itself (prompt too long,
     * payload too big, malformed body) rather than a property of the backend
     * (network, overload, transient API hiccup). Retrying these on a
     * different backend produces the same failure; the right move is to
     * surface immediately so the caller can fix the request shape.
     *
     * <p>Source incident: 2026-04-27 test-node β looped for 9.5h on the same
     * 240k-token prompt, hammering the cross-zone NATS backend ~10×/sec
     * with the same {@code exceed_context_size_error}. The router kept
     * calling {@code selectBackendExcluding} but with only one backend
     * configured the request just failed faster; the wasted CPU was in
     * the backoff-free retry loop and the per-request Jackson serialization.</p>
     */
    private static final List<String> PERMANENT_ERROR_PATTERNS = List.of(
        "exceed_context_size",                  // llama-server token-budget reject
        "exceeds the available context",          // llama.cpp HTTP 400 body phrasing
        "context size",                          // generic ctx-size phrasing
        "Maximum context length",                 // OpenAI-style phrasing
        "payload size exceed",                    // NATS server-side max-payload reject
        "Message payload size exceed");           // jnats client wrapping

    /** The model server's own word that it is up and its model is not in yet. */
    static boolean isStillLoading(String errMsg) {
        if (errMsg == null) return false;
        var lower = errMsg.toLowerCase();
        return lower.contains("http 503") && lower.contains("loading model");
    }

    static final Duration LOADING_RETRY_DELAY = Duration.ofSeconds(10);
    static final int LOADING_RETRIES_MAX = 30;
    private final Map<String, Integer> loadingRetries = new HashMap<>();
    /** A full context pool: asked again every {@link #POOL_WAIT}, up to {@link #POOL_WAITS_MAX} times. */
    static volatile Duration POOL_WAIT = Duration.ofSeconds(10);   // volatile: tests shorten it
    static final int POOL_WAITS_MAX = 18;
    private final Map<String, Integer> poolWaits = new HashMap<>();
    private final TimerScheduler<Command> timers;

    /** A request held while the model server loaded, asked again. */
    private record RetryAfterLoading(InferFailure failure) implements Command {}

    private Behavior<Command> onRetryAfterLoading(RetryAfterLoading msg) {
        var f = msg.failure();
        var backend = findBackendByName(f.failedBackend());
        if (backend == null) {
            loadingRetries.remove(f.requestId());
            poolWaits.remove(f.requestId());
            f.replyTo().tell(new InferError(f.requestId(), f.error()));
            return this;
        }
        dispatchWithRetry(backend, f.chatReq(), f.requestId(), f.replyTo(), f.localOnly(), f.compactRounds(), f.fallbackAttempted());
        return this;
    }

    /** Our HTTP client gave up waiting; the backend may still be working. */
    static boolean isClientTimeout(String errMsg) {
        if (errMsg == null) return false;
        var m = errMsg.toLowerCase(java.util.Locale.ROOT);
        return m.contains("httptimeoutexception") || m.contains("request timed out") || m.contains("timed out");
    }

    private static boolean isPermanentInferenceError(String errMsg) {
        if (errMsg == null || errMsg.isBlank()) return false;
        var lower = errMsg.toLowerCase();
        for (var pattern : PERMANENT_ERROR_PATTERNS) {
            if (lower.contains(pattern.toLowerCase())) return true;
        }
        return false;
    }

    /**
     * The subset of permanent errors that a SMALLER PROMPT would fix: the prompt
     * didn't fit the backend's context window. Distinct from the rest of
     * {@link #PERMANENT_ERROR_PATTERNS} (malformed body, oversized wire payload),
     * which compaction cannot help.
     */
    private static final List<String> CONTEXT_OVERFLOW_PATTERNS = List.of(
        "exceeds the available context",     // llama.cpp HTTP 400 body
        "maximum context length",            // OpenAI-style
        "context size");                     // generic

    static boolean isContextOverflowError(String errMsg) {
        if (errMsg == null || errMsg.isBlank()) return false;
        var lower = errMsg.toLowerCase();
        for (var p : CONTEXT_OVERFLOW_PATTERNS) {
            if (lower.contains(p)) return true;
        }
        return false;
    }

    /**
     * llama.cpp reports both numbers in the 400 body:
     * {@code request (11458 tokens) exceeds the available context size (8192 tokens)}.
     * We want the SECOND one — the window we have to fit inside. Returns 0 when the
     * message carries no usable number (caller then skips compaction and fails honestly
     * rather than guessing a window and silently truncating the prompt).
     */
    static int parseAvailableContext(String errMsg) {
        if (errMsg == null) return 0;
        var m = CTX_AVAILABLE.matcher(errMsg);
        if (m.find()) {
            try {
                return Integer.parseInt(m.group(1));
            } catch (NumberFormatException ignored) {
                return 0;
            }
        }
        return 0;
    }

    private static final Pattern CTX_AVAILABLE = Pattern.compile(
        "(?:available context size|maximum context length)\\D{0,20}?(\\d{3,7})",
        Pattern.CASE_INSENSITIVE);

    /**
     * Rough token estimate, deliberately pessimistic so compaction overshoots into
     * safety: a prompt that still overflows costs the user a dead turn, whereas one
     * trimmed a little too hard merely loses some history.
     *
     * <p>Script-aware, because "chars / 3" is an English assumption. CJK text runs
     * closer to ONE token per character, so a Japanese household — a supported locale —
     * would have its prompt under-counted ~3× and overflow anyway. Counting CJK
     * codepoints at 1 token and the rest at 3 chars/token keeps the estimate on the
     * safe side of the real tokenizer in both scripts.</p>
     */
    static int estimateTokens(String s) {
        if (s == null) return 0;
        int cjk = 0;
        int other = 0;
        for (int i = 0; i < s.length(); ) {
            int cp = s.codePointAt(i);
            if (isCjk(cp)) cjk++; else other++;
            i += Character.charCount(cp);
        }
        return cjk + (other / 3) + 1;
    }

    /** CJK ideographs, kana, and Hangul — the ranges where ~1 char ≈ 1 token. */
    private static boolean isCjk(int cp) {
        return (cp >= 0x3040 && cp <= 0x30FF)     // hiragana + katakana
            || (cp >= 0x3400 && cp <= 0x4DBF)     // CJK ext A
            || (cp >= 0x4E00 && cp <= 0x9FFF)     // CJK unified
            || (cp >= 0xAC00 && cp <= 0xD7AF)     // Hangul syllables
            || (cp >= 0xF900 && cp <= 0xFAFF);    // CJK compatibility
    }

    /**
     * Shrink a chat request to fit {@code window} tokens. The server's verdict is the
     * truth: the request overflowed by the number of tokens it reported, whatever our
     * estimate says, so compaction removes at least that much plus a margin.
     *
     * <p>What goes first: history — the oldest non-system messages, never the last
     * message (the turn being answered). What goes next: the largest system layers,
     * trimmed from their ends — never the first message (the language pin / identity)
     * and never the last. Only then, as a last resort, the first message itself.
     *
     * <p>A prompt assembled for her own time has NO user turn — twenty system layers and
     * nothing else — and the first version of this returned null for that shape, so
     * every own-time overflow fell through to "failing fast" and the never-silent guard
     * spoke a tool's summary in her place (second-node, 2026-09-03→06: 40 overflows, 0
     * compactions, while the code sat right here).
     *
     * @return a compacted copy, or {@code null} when nothing can be removed
     *         (caller then surfaces an honest failure).
     */
    static InferenceClient.ChatRequest compactToFit(
            InferenceClient.ChatRequest req, int window) {
        return compactToFit(req, window, 0);
    }

    static InferenceClient.ChatRequest compactToFit(
            InferenceClient.ChatRequest req, int window, int reportedTokens) {
        return compactToFit(req, window, reportedTokens, 1);
    }

    /** How many times an overflowing prompt is compacted and retried before the honest failure. */
    static final int MAX_COMPACT_ROUNDS = 3;

    /** Round 1 removes the margin once, round 2 twice, round 3 four times. */
    static int compactMarginMultiplier(int round) {
        return 1 << Math.max(0, Math.min(round, MAX_COMPACT_ROUNDS) - 1);
    }

    /** {@code marginMultiplier} scales the safety margin — a later round after a retry that still overflowed. */
    static InferenceClient.ChatRequest compactToFit(
            InferenceClient.ChatRequest req, int window, int reportedTokens, int marginMultiplier) {
        if (req == null || req.messages() == null || req.messages().isEmpty()) return null;
        int margin = ctxSafetyMargin(window) * Math.max(1, marginMultiplier);
        var reserve = (req.maxTokens() != null ? req.maxTokens() : 256) + margin;
        var budget = window - reserve;
        if (budget <= 0) return null;
        var msgs = new ArrayList<>(req.messages());
        int estimated = msgs.stream().mapToInt(m -> estimateTokens(m.content())).sum();
        // Remove at least what the server said we were over by (plus the margin), and at
        // least what our own estimate says — whichever asks for more. When the server
        // overflowed on a prompt our estimate liked, shrink by the margin anyway.
        int need = Math.max(estimated - budget,
            reportedTokens > 0 ? reportedTokens - window + margin : 0);
        if (need <= 0) need = margin;
        int removed = 0;

        // 1. History: the oldest non-system message that is neither the last message
        //    nor the last user turn. The chat template raises on a prompt with no user
        //    turn, and llama-server shaping (ensureUserTurn) puts its synthetic one at
        //    position 1 — exactly where "oldest non-system" looks first. Live 2026-09-06:
        //    seven of eight own-time compactions came back "No user query found".
        while (removed < need && msgs.size() > 1) {
            int lastUser = lastUserIndex(msgs);
            int idx = -1;
            for (int k = 0; k < msgs.size() - 1; k++) {
                if ("system".equalsIgnoreCase(msgs.get(k).role()) || k == lastUser) continue;
                idx = k;
                break;
            }
            if (idx < 0) break;
            removed += estimateTokens(msgs.get(idx).content());
            msgs.remove(idx);
        }

        // 2. System layers between the first and the last message, largest first,
        //    trimmed from the end down to a head.
        while (removed < need) {
            int idx = -1, best = 0;
            for (int k = 1; k < msgs.size() - 1; k++) {
                var m = msgs.get(k);
                if (!"system".equalsIgnoreCase(m.role())) continue;
                int t = estimateTokens(m.content());
                if (t > best) { best = t; idx = k; }
            }
            if (idx < 0 || best <= COMPACT_HEAD_TOKENS) break;
            int keep = Math.max(COMPACT_HEAD_TOKENS, best - (need - removed));
            var m = msgs.get(idx);
            var head = truncateToTokens(m.content(), keep);
            int left = estimateTokens(head);
            if (head.isBlank() || left >= best) { removed += best; msgs.remove(idx); continue; }
            msgs.set(idx, new InferenceClient.ChatMessage(m.role(), head));
            removed += best - left;
        }

        // 3. Last resort: the first message (system) itself, never the last one.
        if (removed < need && msgs.size() >= 2
                && "system".equalsIgnoreCase(msgs.getFirst().role())) {
            var first = msgs.getFirst();
            int t = estimateTokens(first.content());
            int keep = t - (need - removed);
            if (keep > COMPACT_HEAD_TOKENS) {
                var head = truncateToTokens(first.content(), keep);
                if (!head.isBlank()) {
                    removed += t - estimateTokens(head);
                    msgs.set(0, new InferenceClient.ChatMessage(first.role(), head));
                }
            }
        }
        // 4. Whatever is left over budget lives in a message the steps above protect: the last
        //    user turn, or a first message that is not a system layer. Two turns after a
        //    restart (household node 2026-09-08 16:29, 17133 and 17200 tokens against 16384)
        //    had no history to drop and a small system prompt; round 1 freed 153 tokens,
        //    round 2 nothing, and she failed fast on a prompt that a shear would have fitted.
        //    Cut the middle out of the largest message, keeping its head (what it is) and
        //    its tail (the question is usually last), until the budget is met.
        while (removed < need && !msgs.isEmpty()) {
            int idx = -1, best = 0;
            for (int k = 0; k < msgs.size(); k++) {
                int t = estimateTokens(msgs.get(k).content());
                if (t > best) { best = t; idx = k; }
            }
            if (idx < 0 || best <= COMPACT_SHEAR_MIN_TOKENS) break;
            int keep = Math.max(COMPACT_SHEAR_MIN_TOKENS, best - (need - removed));
            if (keep >= best) break;
            var m = msgs.get(idx);
            var sheared = shearToTokens(m.content(), keep);
            int left = estimateTokens(sheared);
            if (left >= best) break;
            msgs.set(idx, new InferenceClient.ChatMessage(m.role(), sheared, m.toolCalls(), m.toolCallId()));
            removed += best - left;
        }
        // 5. The tools. Every schema rides along on every turn, and on a full menu they are
        //    most of the prompt: 188 schemas ≈ 17k tokens against a 16,384 window left the
        //    messages nothing to give (household node 2026-09-12, six permanent overflows in
        //    six hours). Keep the head of the list — it arrives ranked — plus the escape
        //    hatch; if that is still too much, or the list was short already, send none:
        //    a turn she can speak beats a turn that errors. Only once the messages have
        //    nothing more to give — an earlier round that shrank a message keeps its tools.
        var tools = req.tools();
        boolean toolsDropped = false;
        if (removed <= 0 && tools != null && !tools.isEmpty()) {
            int toolTokens = estimateToolTokens(tools);
            var kept = keepRankedHead(tools, COMPACT_TOOL_HEAD);
            int keptTokens = estimateToolTokens(kept);
            if (kept.size() < tools.size() && toolTokens - keptTokens >= need - removed) {
                removed += toolTokens - keptTokens;
                tools = kept;
            } else {
                removed += toolTokens;
                tools = null;
                toolsDropped = true;
            }
        }
        if (removed <= 0) return null;
        return withMessagesAndTools(req, msgs, tools, toolsDropped);
    }

    /** How many ranked tools survive a compaction that has to shed schemas. */
    static final int COMPACT_TOOL_HEAD = 8;
    static final String ESCAPE_HATCH_TOOL = "use_item";

    /** The first {@code k} tools in their given (ranked) order, plus the escape hatch wherever it sat. */
    static List<InferenceClient.ToolDefinition> keepRankedHead(
            List<InferenceClient.ToolDefinition> tools, int k) {
        if (tools == null) return null;
        var out = new ArrayList<InferenceClient.ToolDefinition>();
        InferenceClient.ToolDefinition hatch = null;
        for (var t : tools) {
            var nm = t != null && t.function() != null ? t.function().name() : null;
            if (ESCAPE_HATCH_TOOL.equals(nm)) hatch = t;
            else if (out.size() < k) out.add(t);
        }
        if (hatch != null) out.add(hatch);
        return out;
    }

    private static final ObjectMapper TOOL_TOKEN_MAPPER = new ObjectMapper();

    /** Roughly what {@code tools} cost on the wire, by the same estimate the messages use. */
    static int estimateToolTokens(List<InferenceClient.ToolDefinition> tools) {
        if (tools == null || tools.isEmpty()) return 0;
        int total = 0;
        for (var t : tools) {
            try {
                total += estimateTokens(TOOL_TOKEN_MAPPER.writeValueAsString(t));
            } catch (Exception e) {
                total += estimateTokens(String.valueOf(t));
            }
        }
        return total;
    }

    private static InferenceClient.ChatRequest withMessagesAndTools(
            InferenceClient.ChatRequest r, List<InferenceClient.ChatMessage> msgs,
            List<InferenceClient.ToolDefinition> tools, boolean toolsDropped) {
        return new InferenceClient.ChatRequest(
            r.model(), msgs, r.maxTokens(), r.temperature(), r.topP(), r.stop(),
            r.grammar(), r.format(), tools, toolsDropped ? null : r.toolChoice(),
            r.presencePenalty(), r.repeatPenalty(), r.registerMix());
    }

    /** A trimmed layer keeps at least this many tokens, so its heading survives. */
    private static final int COMPACT_HEAD_TOKENS = 8;
    /** A sheared message keeps at least this many tokens between its head and its tail. */
    static final int COMPACT_SHEAR_MIN_TOKENS = 64;
    static final String COMPACT_ELISION = "\n[… the middle of this was cut to fit the context window …]\n";

    /** Keep the head and the tail of {@code s}, about {@code tokens} in all, with an elision mark between. */
    static String shearToTokens(String s, int tokens) {
        if (s == null) return "";
        int total = estimateTokens(s);
        int mark = estimateTokens(COMPACT_ELISION);
        if (total <= tokens || tokens <= mark) return s;
        int keep = tokens - mark;
        var head = truncateToTokens(s, keep / 2);
        var tail = tailToTokens(s, keep - keep / 2);
        return head + COMPACT_ELISION + tail;
    }

    /** The last {@code tokens} worth of {@code s}, by the same accounting as {@link #truncateToTokens}. */
    private static String tailToTokens(String s, int tokens) {
        if (s == null || tokens <= 0) return "";
        if (estimateTokens(s) <= tokens) return s;
        int budget = 0;
        int i = s.length();
        while (i > 0) {
            int cp = s.codePointBefore(i);
            budget += isCjk(cp) ? 3 : 1;
            if (budget > tokens * 3) break;
            i -= Character.charCount(cp);
        }
        return s.substring(i);
    }

    /** One line naming where the tokens of a request live, for the log when compaction cannot fit it. */
    static String describeShape(InferenceClient.ChatRequest req) {
        if (req == null || req.messages() == null) return "no messages";
        var sb = new StringBuilder(req.messages().size() + " message(s) [");
        for (int k = 0; k < req.messages().size(); k++) {
            var m = req.messages().get(k);
            if (k > 0) sb.append(", ");
            sb.append(m.role()).append(':').append(estimateTokens(m.content()));
        }
        sb.append("], tools=").append(req.tools() == null ? 0 : req.tools().size());
        return sb.toString();
    }

    /** Index of the newest user-role message, or -1. */
    static int lastUserIndex(List<InferenceClient.ChatMessage> msgs) {
        for (int k = msgs.size() - 1; k >= 0; k--) {
            var m = msgs.get(k);
            if (m != null && "user".equalsIgnoreCase(m.role())) return k;
        }
        return -1;
    }

    /**
     * Chat-template and tool-schema overhead our char-based estimate cannot see: a
     * fixed 512 plus a sixteenth of the window (the 16K drive overflowed by up to a
     * thousand tokens on prompts the estimate called safe).
     */
    static int ctxSafetyMargin(int window) {
        return 512 + Math.max(0, window) / 16;
    }

    /**
     * Whether a prompt our estimate sizes at {@code needed} tokens goes out whole to a backend
     * with this window. Our count is four characters a token and undercounts: a prompt it put
     * under 8,192 was 8,271 to the server, was refused, and the turn timed out on the retry
     * (household node, 2026-10-19). So it fits only with the margin to spare.
     */
    static boolean fitsWindow(int needed, int window) {
        return window <= 0 || needed <= window - ctxSafetyMargin(window);
    }

    /**
     * llama.cpp also reports the size of the request that overflowed:
     * {@code request (16869 tokens) exceeds ...}. Returns 0 when absent.
     */
    /**
     * What a request needs of a window, by the assembler's own measure (four characters a token,
     * the response reserved), so a prompt the assembler kept under its ceiling for an 8K backend is
     * not shrunk for one. The pessimistic {@link #estimateTokens(String)} is for compaction, where
     * overshooting is the safe side.
     */
    static int promptTokensLenient(InferenceClient.ChatRequest req) {
        if (req == null || req.messages() == null) return 0;
        long chars = 0;
        for (var m : req.messages()) chars += m.content() == null ? 0 : m.content().length();
        return (int) (chars / 4) + 1 + (req.maxTokens() != null ? req.maxTokens() : 256);
    }

    static int parseRequestTokens(String errMsg) {
        if (errMsg == null) return 0;
        var m = CTX_REQUEST.matcher(errMsg);
        if (m.find()) {
            try { return Integer.parseInt(m.group(1)); } catch (NumberFormatException ignored) { return 0; }
        }
        return 0;
    }
    private static final Pattern CTX_REQUEST = Pattern.compile(
        "request \\((\\d{3,7}) tokens\\)", Pattern.CASE_INSENSITIVE);

    /**
     * Clip to a token budget using the same script-aware accounting as
     * {@link #estimateTokens} — a chars = tokens*3 shortcut would under-truncate CJK
     * by ~3× and hand back a string that still overflows.
     */
    private static String truncateToTokens(String s, int tokens) {
        if (s == null || tokens <= 0) return "";
        if (estimateTokens(s) <= tokens) return s;
        int budget = 0;
        int i = 0;
        while (i < s.length()) {
            int cp = s.codePointAt(i);
            budget += isCjk(cp) ? 3 : 1;          // 3 units per CJK char, 1 per other
            if (budget > tokens * 3) break;       // 3 units == 1 token
            i += Character.charCount(cp);
        }
        return s.substring(0, i);
    }

    private static InferenceClient.ChatRequest withMessages(
            InferenceClient.ChatRequest r, List<InferenceClient.ChatMessage> msgs) {
        return new InferenceClient.ChatRequest(
            r.model(), msgs, r.maxTokens(), r.temperature(), r.topP(), r.stop(),
            r.grammar(), r.format(), r.tools(), r.toolChoice(),
            r.presencePenalty(), r.repeatPenalty(), r.registerMix());
    }

    private InferenceBackend findBackendByName(String name) {
        if (name == null) return null;
        for (var b : backends) {
            if (name.equals(b.name())) return b;
        }
        return null;
    }

    private static String summarize(String err) {
        if (err == null) return "";
        var oneLine = err.replaceAll("\\s+", " ").strip();
        return oneLine.length() > 120 ? oneLine.substring(0, 120) + "..." : oneLine;
    }

    /**
     * Dispatch to a backend and route the outcome back through the actor. Shared by the
     * compaction retry and the cross-backend fallback so BOTH preserve tool calls — the
     * fallback previously read only {@code content} and silently dropped any tool_call,
     * which turned a 9B failure into a companion that talks about acting without acting.
     */
    /**
     * A caller that has stopped waiting takes its request back: off the line if it is still
     * waiting, off the wire if it is being answered. Before this a request ran on after its
     * caller gave up on it. On a one-slot lane every later request then started its clock
     * behind a reply nobody would read, and none could finish (a household's 0.5.4 report of
     * the language healer on a CPU voice lane, 2026-10-05).
     */
    private Behavior<Command> onCancelRequest(CancelRequest c) {
        var id = c.requestId();
        if (id == null) return this;
        for (var e : inferenceQueue.entries()) {
            if (id.equals(requestIdOf(e.item()))) {
                var r = replyToOf(e.item());
                if (r != null) r.tell(new InferError(id, "cancelled by its caller"));
            }
        }
        int waiting = inferenceQueue.removeIf(cmd -> id.equals(requestIdOf(cmd)));
        if (waiting > 0) {
            log.info("Request {} cancelled by its caller while waiting in line", id);
            updateSnapshot();
            return this;
        }
        var f = onTheWire.get(id);
        if (f != null && !f.isDone()) {
            cancelled.add(id);
            log.info("Request {} cancelled by its caller; taking it off the wire", id);
            f.cancel(true);   // its failure ends it in onInferFailure: slot back, no fallback
        }
        return this;
    }

    private static String requestIdOf(Command cmd) {
        return switch (cmd) {
            case InferRequest r -> r.requestId();
            case ChatRequest r -> r.requestId();
            case ToolInferRequest r -> r.requestId();
            default -> null;
        };
    }

    private static ActorRef<InferResponse> replyToOf(Command cmd) {
        return switch (cmd) {
            case InferRequest r -> r.replyTo();
            case ChatRequest r -> r.replyTo();
            case ToolInferRequest r -> r.replyTo();
            default -> null;
        };
    }

    private void dispatchWithRetry(InferenceBackend backend,
                                   InferenceClient.ChatRequest chatReq,
                                   String requestId,
                                   ActorRef<InferResponse> replyTo,
                                   boolean localOnly,
                                   int compactRounds,
                                   boolean fallbackAttempted) {
        var self = getContext().getSelf();
        startedAt.putIfAbsent(requestId, System.nanoTime());
        // A prompt larger than the window this backend is known to run with is shrunk here,
        // once, instead of going out whole to be refused.
        int window = BackendWindows.of(backend.name());
        int needed = window > 0 ? promptTokensLenient(chatReq) : 0;
        InferenceClient.ChatRequest fitted = null;
        if (!fitsWindow(needed, window)) {
            fitted = compactToFit(chatReq, window, 0, 1);
            if (fitted != null) {
                log.info("Prompt of ~{} tokens shrunk to the {}-token window of '{}' before sending {}",
                    needed, window, backend.name(), requestId);
            }
        }
        final var req = fitted != null ? fitted : chatReq;
        var call = backend.chatCompletion(req);
        onTheWire.put(requestId, call);
        call
            .thenAccept(resp -> self.tell(new InferResult(requestId,
                    renderContent(resp), backend.name(), resp.usage(), replyTo)))
            .exceptionally(ex -> {
                self.tell(new InferFailure(requestId, ex.getMessage(), backend.name(),
                    req, replyTo, localOnly, compactRounds, fallbackAttempted));
                return null;
            });
    }

    /**
     * Collapse a chat response into the content string the CompanionActor parses,
     * serializing any tool_call into the ```json action block ActionParser expects.
     */
    private String renderContent(InferenceClient.ChatResponse resp) {
        return foldedContent(resp);
    }

    // --- Queue management ---

    /**
     * Process queued requests up to maxConcurrency.
     * Called after each inference completion (success or failure).
     */
    private void drainQueue() {
        while (inferenceInFlightCount < maxConcurrency && !inferenceQueue.isEmpty()) {
            var queued = inferenceQueue.poll(System.currentTimeMillis());
            if (queued == null) break;
            log.info("Draining queued request (in-flight: {}/{}, remaining: {})",
                inferenceInFlightCount, maxConcurrency, inferenceQueue.size());
            switch (queued) {
                case InferRequest r -> executeInferRequest(r);
                case ChatRequest r -> { if (!tryHousehold(r)) executeChatRequest(r); }
                case ToolInferRequest r -> executeToolInferRequest(r);
                default -> log.warn("Unknown queued command type: {}", queued.getClass());
            }
        }
    }

    private Behavior<Command> onHealthCheckTick(HealthCheckTick tick) {
        runHealthChecks();
        return this;
    }

    private Behavior<Command> onHealthCheckResult(HealthCheckResult result) {
        var prev = healthStatus.put(result.backendName(), result.healthy());
        brainHeartbeat(result.backendName(), result.healthy());
        if (prev != null && prev != result.healthy()) {
            log.info("Backend '{}' health: {}", result.backendName(),
                    result.healthy() ? "UP" : "DOWN");
        }
        // A backend that is up and whose window is not known yet is asked for it, a few times
        // while it answers nothing (every backend starts as "healthy" in this map, so there is no
        // up-transition to wait for: the household node's brain was never asked, 2026-10-09).
        if (result.healthy() && BackendWindows.of(result.backendName()) == 0
                && windowAsks.merge(result.backendName(), 1, Integer::sum) <= WINDOW_ASKS) {
            var backend = findBackendByName(result.backendName());
            if (backend != null) Thread.ofVirtual().name("window-" + result.backendName()).start(() -> learnWindow(backend));
        }
        if (!result.healthy()) windowAsks.remove(result.backendName());
        // A backend that listed no models at boot is asked what it serves once it is up, so its
        // lanes are registered: a GPU box that was down at boot stayed "models: []" and the whole
        // household ran on the local voice until the next restart (2026-10-19).
        if (result.healthy() && capabilityRegistry != null) {
            var b = findBackendByName(result.backendName());
            if (b != null && b.models().isEmpty() && (b instanceof InferenceBackend.Ollama || b instanceof InferenceBackend.LlamaServer)
                    && modelAsks.merge(b.name(), 1, Integer::sum) <= WINDOW_ASKS) {
                var self = getContext().getSelf();
                Thread.ofVirtual().name("models-" + b.name()).start(() -> {
                    var models = InferenceConfig.modelsServedBy(b);
                    if (!models.isEmpty()) self.tell(new ModelsDiscovered(b.name(), models));
                });
            }
        }
        return this;
    }

    /** How many times a backend with no model list was asked what it serves since it came up. */
    private final java.util.Map<String, Integer> modelAsks = new java.util.concurrent.ConcurrentHashMap<>();

    /** A backend said what it serves, after boot. */
    private record ModelsDiscovered(String backendName, List<String> models) implements Command {}

    private Behavior<Command> onModelsDiscovered(ModelsDiscovered d) {
        for (int i = 0; i < backends.size(); i++) {
            var b = backends.get(i);
            if (!b.name().equals(d.backendName()) || !b.models().isEmpty()) continue;
            var known = b.withModels(d.models());
            backends.set(i, known);
            if (capabilityRegistry != null) {
                capabilityRegistry.registerBackend(known, d.models(), CapabilityRegistry.largestLocalModelSize(backends));
                capabilityRegistry.rankDefaultLane(backends);
                capabilityRegistry.ensureReasoning(backends);
                // The brain came up after the node did: it takes every lane now, as it would have at boot.
                if (WyrdConfig.get().singleBrain()) CapabilityRegistry.registerSingleBrain(capabilityRegistry, backends, defaultModel);
            }
            log.info("Backend '{}' says it serves {} — its lanes are registered", b.name(), d.models());
        }
        return this;
    }

    /** How many times each backend was asked for its window since it last came up. */
    private final java.util.Map<String, Integer> windowAsks = new java.util.concurrent.ConcurrentHashMap<>();
    /** A backend that never says is left alone after this many health ticks. */
    static final int WINDOW_ASKS = 10;

    /** Ask a live backend what window it runs with; nothing is recorded when it does not say. */
    static void learnWindow(InferenceBackend backend) {
        var url = backend.url();
        if (url == null || !url.startsWith("http")) return;
        switch (backend) {
            case InferenceBackend.LlamaServer b ->
                BackendWindows.learnedFromLlamaProps(b.name(), url, InferenceConfig.readBody(url + "/props", 1500), "/props");
            case InferenceBackend.Mlx b ->
                BackendWindows.learnedFromLlamaProps(b.name(), url, InferenceConfig.readBody(url + "/props", 1500), "/props");
            case InferenceBackend.Ollama b -> {
                int w = BackendWindows.windowFromOllamaPs(InferenceConfig.readBody(url + "/api/ps", 1500));
                if (w <= 0 && !b.models().isEmpty()) {
                    w = BackendWindows.windowFromOllamaShow(InferenceConfig.postJson(url + "/api/show",
                        "{\"model\":\"" + b.models().get(0).replace("\"", "") + "\"}", 1500));
                }
                BackendWindows.learned(b.name(), w, w > 0 ? "/api/ps or /api/show" : "unknown");
            }
            default -> { }
        }
    }

    // --- Backend selection ---

    /**
     * Resolve model name for the actual API request.
     * Handles "default" → backend's first model, and "cap:*" → capability registry model.
     */
    /**
     * Consolidate multiple system messages into a single system message at position 0.
     * Required for chat templates (e.g., Qwen3.5) that enforce "system must be first."
     */
    /**
     * The outgoing messages, saying what the request knows about today. Applied
     * to the copy that leaves for the backend, after the template's own reshaping,
     * so the stored history, the loop's messages and the night's corpus never hold
     * the line. A request that declared nothing gets the date and time as sent.
     */
    static List<InferenceClient.ChatMessage> stampToday(
            NowLine now, List<InferenceClient.ChatMessage> messages) {
        return (now != null ? now : NowLine.dateTime()).stamp(messages, NowLine.zone());
    }

    /** The user turn the product adds where the template needs one: it invites her own words. */
    static final String SYNTHETIC_USER_TURN = "Given what you just found, answer in your own words.";

    /**
     * Never send a list that ends on a plain assistant message. llama-server treats a trailing
     * assistant message as a prefill (prefill_assistant is on by default): it continues that
     * message and returns the prefix inside the reply. The turn after her own library read ended
     * on her own lines, and they came back as a new line of 3,000 characters with the answer in it
     * twice (household node, 2026-09-23 04:57 and 07:21). No caller wants a continuation; a
     * tool call or a tool result at the end is left as it is. Runs before {@link #ensureUserTurn},
     * which then finds the turn this adds.
     */
    static List<InferenceClient.ChatMessage> endOnATurnToAnswer(
            List<InferenceClient.ChatMessage> messages) {
        if (messages == null || messages.isEmpty()) return messages;
        var last = messages.get(messages.size() - 1);
        if (last == null || !"assistant".equals(last.role())
                || last.toolCalls() != null || last.toolCallId() != null) {
            return messages;
        }
        var out = new ArrayList<InferenceClient.ChatMessage>(messages.size() + 1);
        out.addAll(messages);
        out.add(new InferenceClient.ChatMessage("user", SYNTHETIC_USER_TURN));
        log.debug("Added a user turn after a trailing assistant message — llama-server would "
            + "continue it ({} messages)", messages.size());
        return out;
    }

    /**
     * Guarantee at least one user-role message.
     *
     * <p>The Qwen chat template scans backwards for the last user turn to decide
     * multi-step tool handling, and <b>raises</b> if it finds none:</p>
     *
     * <pre>Jinja Exception: No user query found in messages.  (HTTP 400)</pre>
     *
     * <p>A tool-result follow-up is naturally system + assistant + tool with no
     * user turn, so <b>every</b> follow-up after a tool call failed on both
     * backends. Observed live 2026-08-07: the companion ran a tool, could not
     * speak about the result, and the never-silent guard read out the raw digest
     * — "it returned raw data I couldn't read as an answer". It read as a
     * retrieval failure and was nothing of the kind.</p>
     *
     * <p>Sibling of {@link #consolidateSystemMessages} — same class of defect
     * (the template's shape requirements), same place to fix it.</p>
     */
    static List<InferenceClient.ChatMessage> ensureUserTurn(
            List<InferenceClient.ChatMessage> messages) {
        if (messages == null || messages.isEmpty()) return messages;
        for (var m : messages) {
            if (m != null && "user".equals(m.role())) return messages;
        }
        // Insert after a leading system message so the template still finds the
        // system prompt at position 0.
        var out = new ArrayList<InferenceClient.ChatMessage>(messages.size() + 1);
        int insertAt = (!messages.isEmpty() && messages.get(0) != null
            && "system".equals(messages.get(0).role())) ? 1 : 0;
        out.addAll(messages.subList(0, insertAt));
        out.add(new InferenceClient.ChatMessage("user", SYNTHETIC_USER_TURN));
        out.addAll(messages.subList(insertAt, messages.size()));
        log.debug("Inserted a synthetic user turn — the chat template rejects "
            + "message lists without one ({} messages)", messages.size());
        return out;
    }

    private static List<InferenceClient.ChatMessage> consolidateSystemMessages(
            List<InferenceClient.ChatMessage> messages) {
        if (messages == null || messages.size() <= 1) return messages;

        var systemParts = new ArrayList<String>();
        var consolidated = new ArrayList<InferenceClient.ChatMessage>();

        for (var msg : messages) {
            if ("system".equals(msg.role())) {
                systemParts.add(msg.content());
            } else {
                consolidated.add(msg);
            }
        }

        if (systemParts.isEmpty()) return messages;

        // Single consolidated system message at position 0
        consolidated.addFirst(new InferenceClient.ChatMessage("system",
            String.join("\n\n", systemParts)));
        return consolidated;
    }

    private String resolveModel(String model, InferenceBackend backend) {
        if ("default".equals(model) && !backend.models().isEmpty()) {
            return backend.models().getFirst();
        }
        // Cold-start race: "default" with an empty models() means the config-time
        // /v1/models probe lost the race against a still-loading backend (e.g. a
        // 9B MLX server that takes ~30-60s to load). Sending "default" literally
        // makes mlx_lm.server treat it as a HF repo id and 404. Re-resolve the
        // real model id lazily from the live backend and cache it — self-heals on
        // the first request after the model finishes loading.
        if ("default".equals(model)) {
            var cached = lazyModelCache.get(backend.name());
            if (cached != null) {
                return cached;
            }
            var probed = probeBackendModel(backend);
            if (probed != null) {
                lazyModelCache.put(backend.name(), probed);
                log.info("Lazily resolved model for backend '{}' → '{}' (config-time probe had raced empty)",
                        backend.name(), probed);
                return probed;
            }
        }
        // Resolve capability prefix to actual model name
        if (model != null && model.startsWith("cap:")) {
            if (capabilityRegistry != null) {
                var capability = model.substring(4);
                var resolved = capabilityRegistry.resolve(capability);
                if (resolved.isPresent()) {
                    return resolved.get().model();
                }
            }
            // No registry or capability not found — fallback to default model
            return defaultModel;
        }
        return model;
    }

    /**
     * Live-probe a backend's {@code /v1/models} to discover its loaded model id.
     * Used by {@link #resolveModel} to recover from the config-time discovery
     * race (a 9B MLX server still loading when the router was built). Returns
     * {@code null} if the backend has no HTTP client, is unreachable, or is
     * still loading — the caller then falls back to {@code "default"}.
     */
    private static String probeBackendModel(InferenceBackend backend) {
        var client = backend.client();
        if (client == null) {
            return null;
        }
        try {
            var conn = (HttpURLConnection)
                URI.create(client.getBaseUrl() + "/v1/models").toURL().openConnection();
            conn.setConnectTimeout(2000);
            conn.setReadTimeout(2000);
            if (conn.getResponseCode() == 200) {
                var root = new ObjectMapper()
                    .readTree(new String(conn.getInputStream().readAllBytes()));
                var data = root.get("data");
                if (data != null && data.isArray() && !data.isEmpty()) {
                    var id = data.get(0).get("id");
                    if (id != null && !id.asText("").isBlank()) {
                        return id.asText();
                    }
                }
            }
        } catch (Exception e) {
            // unreachable or still loading — caller falls back to "default"
        }
        return null;
    }

    private InferenceBackend selectBackend(String model) {
        return selectBackend(model, false);
    }

    /**
     * Select a backend for {@code model}. When {@code excludeRemote=true}, any
     * {@link InferenceBackend.NatsRemote} is filtered out — used by the
     * cross-zone provider to prevent inference loops (it must never serve an
     * incoming NATS request by dispatching another NATS request out).
     */
    private InferenceBackend selectBackend(String model, boolean excludeRemote) {
        // Capability-based routing: "cap:quick", "cap:reasoning", etc.
        if (model != null && model.startsWith("cap:") && capabilityRegistry != null) {
            var capability = model.substring(4);
            var resolved = capabilityRegistry.resolve(capability);
            if (resolved.isPresent()) {
                var entry = resolved.get();
                var backend = selectBackendByName(entry.backendName(), entry.model(), excludeRemote);
                if (backend != null) {
                    log.debug("Capability '{}' → backend '{}', model '{}'",
                        capability, entry.backendName(), entry.model());
                    return backend;
                }
            }
            // Capability not found — fall through to default selection
        }

        // If specific model requested, find a backend that has it
        if (model != null && !model.equals(defaultModel) && !model.startsWith("cap:")) {
            for (var b : backends) {
                if (excludeRemote && b instanceof InferenceBackend.NatsRemote) continue;
                if (held(b.name())) continue;
                if (healthStatus.getOrDefault(b.name(), false)
                        && !b.models().isEmpty() && b.models().contains(model)) {
                    return b;
                }
            }
        }
        // First healthy backend by priority
        for (var b : backends) {
            if (excludeRemote && b instanceof InferenceBackend.NatsRemote) continue;
            if (held(b.name())) continue;
            if (healthStatus.getOrDefault(b.name(), false)) {
                return b;
            }
        }
        // Last resort: first backend regardless of health (might recover)
        for (var b : backends) {
            if (excludeRemote && b instanceof InferenceBackend.NatsRemote) continue;
            if (held(b.name())) continue;
            return b;
        }
        return null;
    }

    private InferenceBackend selectBackendByName(String name, String model) {
        return selectBackendByName(name, model, false);
    }

    private InferenceBackend selectBackendByName(String name, String model, boolean excludeRemote) {
        for (var b : backends) {
            if (b.name().equals(name) && healthStatus.getOrDefault(b.name(), false)) {
                // Honor excludeRemote even on an exact name match — a NatsRemote
                // named "local" would still be wrong to use for a local-only call.
                if (excludeRemote && b instanceof InferenceBackend.NatsRemote) continue;
                if (held(b.name())) continue;
                return b;
            }
        }
        // Fall back to normal selection if preferred not found/healthy
        return selectBackend(model, excludeRemote);
    }

    private InferenceBackend selectBackendExcluding(String excludeName) {
        return selectBackendExcluding(excludeName, false);
    }

    private InferenceBackend selectBackendExcluding(String excludeName, boolean excludeRemote) {
        return selectBackendExcluding(excludeName, excludeRemote, 0);
    }

    /** As above, skipping any backend whose known window is smaller than {@code neededTokens} (0 = any). */
    private InferenceBackend selectBackendExcluding(String excludeName, boolean excludeRemote, int neededTokens) {
        for (var b : backends) {
            if (excludeRemote && b instanceof InferenceBackend.NatsRemote) continue;
            if (held(b.name())) continue;
            if (neededTokens > 0 && BackendWindows.tooSmall(b.name(), neededTokens)) continue;
            if (!b.name().equals(excludeName)
                    && healthStatus.getOrDefault(b.name(), false)) {
                return b;
            }
        }
        return null;
    }

    // --- Remote backend discovery ---

    private static final int REMOTE_BACKEND_PRIORITY_OFFSET = 100;

    private Behavior<Command> onAddRemoteBackend(AddRemoteBackend msg) {
        // Remove existing backend with same name (update scenario)
        backends.removeIf(b -> b.name().equals(msg.name()));
        healthStatus.remove(msg.name());
        // Track household-trust tag — informational for
        // status/logging; the actual preference is carried by the priority the
        // consumer assigns at discovery time.
        if (msg.household()) householdBackendNames.add(msg.name());
        else householdBackendNames.remove(msg.name());

        // nats:// URL → cross-zone via relay req/reply (no HTTP). Requires a
        // NatsRemoteCaller to be registered; if missing we cannot handle this backend.
        if (msg.url() != null && msg.url().startsWith("nats://")) {
            if (natsRemoteCaller == null) {
                log.warn("Skipping NATS remote backend {} — no caller registered", msg.name());
                return this;
            }
            var targetZone = msg.url().substring("nats://".length());
            var localZone = System.getenv().getOrDefault("WYRDSEKAI_ZONE_ID", "local");
            var nats = new InferenceBackend.NatsRemote(
                msg.name(), msg.priority(), msg.models(),
                targetZone, localZone, natsRemoteCaller);
            backends.add(nats);
            attachBrain(msg.name(), msg.type(), msg.url(), msg.priority(), msg.attachedBy());
            remoteBackendNames.add(msg.name());
            healthStatus.put(msg.name(), true);
            backends.sort(Comparator.comparingInt(InferenceBackend::priority));
            log.info("Added NATS remote inference backend: {} → zone '{}' (priority={})",
                msg.name(), targetZone, msg.priority());
            return this;
        }

        // Create backend based on type
        var timeout = Duration.ofSeconds(
            Long.parseLong(System.getenv().getOrDefault("WYRDSEKAI_INFERENCE_TIMEOUT", "120")));
        var client = new InferenceClient(msg.url(), null, timeout,
            new ApiProvider.OpenAI(msg.type()));

        InferenceBackend backend = switch (msg.type()) {
            case "llama-server" -> new InferenceBackend.LlamaServer(
                msg.name(), client, msg.priority(), msg.models(), null);
            case "sglang" -> new InferenceBackend.SGLang(
                msg.name(), client, msg.priority(), msg.models());
            case "ollama" -> new InferenceBackend.Ollama(
                msg.name(), client, msg.priority(), msg.models());
            case "vllm" -> new InferenceBackend.VLLM(
                msg.name(), client, msg.priority(), msg.models());
            default -> new InferenceBackend.LlamaServer(
                msg.name(), client, msg.priority(), msg.models(), null);
        };

        backends.add(backend);
        attachBrain(msg.name(), msg.type(), msg.url(), msg.priority(), msg.attachedBy());
        remoteBackendNames.add(msg.name());
        healthStatus.put(msg.name(), true); // optimistic — health check will verify
        backends.sort(Comparator.comparingInt(InferenceBackend::priority));

        // Immediate health check
        var self = getContext().getSelf();
        backend.healthCheck()
            .thenAccept(healthy -> self.tell(new HealthCheckResult(msg.name(), healthy)));

        log.info("Added remote inference backend: {} (type={}, url={}, priority={})",
            msg.name(), msg.type(), msg.url(), msg.priority());
        return this;
    }

    private Behavior<Command> onRemoveRemoteBackend(RemoveRemoteBackend msg) {
        householdBackendNames.remove(msg.name());
        var removed = backends.removeIf(b -> b.name().equals(msg.name()));
        if (removed) {
            var map = BodyMap.get();
            if (map != null) map.declareGone(BrainLimbs.id(msg.name()), "mesh discovery");
        }
        remoteBackendNames.remove(msg.name());
        healthStatus.remove(msg.name());
        if (removed) {
            log.info("Removed remote inference backend: {}", msg.name());
        }
        return this;
    }

    /**
     * Externally set a known backend's health (task #36 — discovery-driven
     * liveness for cross-zone remotes). Only touches configured backends; an
     * unknown name is ignored so a stale discovery signal can't inject phantom
     * status. Logs on transition so the fast-degrade is visible in the log.
     */
    private Behavior<Command> onSetBackendHealth(SetBackendHealth msg) {
        if (!healthStatus.containsKey(msg.name())) {
            return this; // unknown backend — ignore
        }
        var prev = healthStatus.put(msg.name(), msg.healthy());
        brainHeartbeat(msg.name(), msg.healthy());
        if (prev != null && prev != msg.healthy()) {
            log.info("Backend '{}' health (discovery): {}", msg.name(),
                    msg.healthy() ? "UP" : "DOWN");
        }
        return this;
    }

    // --- Health checks ---

    private void runHealthChecks() {
        var self = getContext().getSelf();
        for (var backend : backends) {
            // Cross-zone NATS remotes (task #36): there's no cheap honest probe
            // over NATS req/reply, so NatsRemote.healthCheck() can only return
            // an optimistic true. Probing it here would resurrect a borrowed
            // peer the discovery loop just marked DOWN via SetBackendHealth,
            // re-selecting a dead 9B and stalling ~120s on the next dispatch.
            // Their liveness is driven authoritatively by the discovery
            // miss-counter instead; leave the current status untouched.
            if (backend instanceof InferenceBackend.NatsRemote) continue;
            backend.healthCheck()
                    .thenAccept(healthy ->
                            self.tell(new HealthCheckResult(backend.name(), healthy)));
        }
    }

    // --- API key injection ---

    /**
     * If the backend is a Cloud backend and we have an ApiKeyProvider with a key for it,
     * create a temporary Cloud backend wrapping a new InferenceClient with the injected key.
     * This supports dynamic key resolution (rotation, per-agent keys) without modifying
     * the persistent backend's client.
     */
    private InferenceBackend maybeInjectApiKey(InferenceBackend backend) {
        if (apiKeyProvider == null) return backend;
        if (!(backend instanceof InferenceBackend.Cloud cloud)) return backend;

        var key = apiKeyProvider.getKey(backend.name());
        if (key == null || key.isBlank()) return backend;

        // Cloud backend's existing client may already have a key from config.
        // The ApiKeyProvider key takes precedence (dynamic > static).
        var existingClient = cloud.client();
        var newClient = new InferenceClient(
                existingClient.getBaseUrl(), key,
                Duration.ofSeconds(30), existingClient.getProvider());
        return new InferenceBackend.Cloud(
                cloud.name(), newClient, cloud.priority(), cloud.models());
    }

    /** Check if a backend name corresponds to a cloud backend. */
    private boolean isCloudBackend(String backendName) {
        return backends.stream()
                .anyMatch(b -> b.name().equals(backendName)
                        && (b instanceof InferenceBackend.Cloud
                            || b instanceof InferenceBackend.ClaudeCli));
    }

    /** Check if a backend was discovered via the mesh (remote node inference). */
    private boolean isRemoteBackend(String backendName) {
        return remoteBackendNames.contains(backendName);
    }
}
