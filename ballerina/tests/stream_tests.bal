// Copyright (c) 2025 WSO2 LLC. (http://www.wso2.org).
//
// WSO2 Inc. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/ai;
import ballerina/test;

const STREAM_SERVICE_URL = "http://localhost:8081/llm";

isolated function streamProvider(string path) returns ModelProvider|ai:Error =>
    new (API_KEY, MINISTRAL_8B_2410, string `${STREAM_SERVICE_URL}/${path}`, maxTokens = 100, temperature = 0.1);

# The chunks a stream produced and the error it ended with, if any.
type StreamResult record {|
    # The chunks received before the stream ended
    ai:ChatMessageChunk[] chunks;
    # The error that ended the stream, or `()` if it ended normally
    ai:Error? err;
|};

# Reads a chunk stream to its end, keeping the chunks received before an error.
#
# + chunks - The stream to read
# + return - The chunks and the error the stream ended with
isolated function readAll(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns StreamResult {
    ai:ChatMessageChunk[] collected = [];
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is () {
            return {chunks: collected, err: ()};
        }
        if next is ai:Error {
            return {chunks: collected, err: next};
        }
        collected.push(next.value);
    }
}

# Reads a text stream to its end, keeping the text received before an error.
#
# + fragments - The stream to read
# + return - The joined text and the error the stream ended with
isolated function readText(stream<string, ai:Error?> fragments) returns [string, ai:Error?] {
    string text = "";
    while true {
        record {|string value;|}|ai:Error? next = fragments.next();
        if next is () {
            return [text, ()];
        }
        if next is ai:Error {
            return [text, next];
        }
        text += next.value;
    }
}

# Opens a chat stream on the given mock path and reads it to its end.
#
# + path - The mock resource
# + tools - The tools to send
# + return - The chunks and the error the stream ended with
isolated function chatStream(string path, ai:ChatCompletionFunctions[] tools = []) returns StreamResult|ai:Error {
    ModelProvider provider = check streamProvider(path);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check provider->chatAsStream({role: ai:USER, content: "Hi"}, tools);
    return readAll(chunks);
}

# Joins the answer text of the given chunks.
#
# + chunks - The chunks
# + return - The joined text
isolated function joinContent(ai:ChatMessageChunk[] chunks) returns string =>
    string:'join("", ...from ai:ChatMessageChunk chunk in chunks
        let string? content = chunk?.content
        where content is string
        select content);

# Returns the finish reason of the last chunk that carries one.
#
# + chunks - The chunks
# + return - The finish reason, or `()` if none carries one
isolated function finalFinishReason(ai:ChatMessageChunk[] chunks) returns ai:FinishReason? {
    ai:FinishReason? finishReason = ();
    foreach ai:ChatMessageChunk chunk in chunks {
        ai:FinishReason? reason = chunk?.finishReason;
        if reason is ai:FinishReason {
            finishReason = reason;
        }
    }
    return finishReason;
}

# Joins the tool-call fragments of the given chunks into whole calls, by index.
#
# + chunks - The chunks
# + return - The calls, keyed by index
isolated function joinToolCalls(ai:ChatMessageChunk[] chunks) returns map<ai:ToolCallChunk> {
    map<ai:ToolCallChunk> calls = {};
    foreach ai:ChatMessageChunk chunk in chunks {
        ai:ToolCallChunk[]? toolCalls = chunk?.toolCalls;
        if toolCalls is () {
            continue;
        }
        foreach ai:ToolCallChunk fragment in toolCalls {
            string key = fragment.index.toString();
            ai:ToolCallChunk? known = calls[key];
            if known is () {
                calls[key] = fragment.clone();
                continue;
            }
            string? id = fragment?.id;
            if id is string {
                known.id = id;
            }
            string? name = fragment?.name;
            if name is string {
                known.name = name;
            }
            string? arguments = fragment?.arguments;
            if arguments is string {
                known.arguments = (known?.arguments ?: "") + arguments;
            }
        }
    }
    return calls;
}

// ── chatAsStream: text and reasoning ──────────────────────────────────────

@test:Config
function testChatStreamText() returns error? {
    StreamResult result = check chatStream("text");
    test:assertEquals(result.err, ());
    test:assertEquals(joinContent(result.chunks), "Hello!");
    test:assertEquals(finalFinishReason(result.chunks), ai:STOP);
    // The opening delta carries only the role and an empty string, so it is not sent.
    test:assertEquals(result.chunks.length(), 3);
    foreach ai:ChatMessageChunk chunk in result.chunks {
        test:assertEquals(chunk.role, ai:ASSISTANT);
        test:assertEquals(chunk?.id, "c1");
        test:assertNotEquals(chunk?.content, "", "empty content must be left out");
        test:assertEquals(chunk?.toolCalls, ());
        test:assertEquals(chunk?.reasoning, ());
    }
    // Only the last chunk carries the finish reason.
    test:assertEquals(result.chunks[0]?.finishReason, ());
    test:assertEquals(result.chunks[2]?.finishReason, ai:STOP);
}

@test:Config
function testChatStreamReasoning() returns error? {
    StreamResult result = check chatStream("reasoning");
    test:assertEquals(result.err, ());
    test:assertEquals(result.chunks.length(), 2);
    test:assertEquals(result.chunks[0]?.reasoning, "weighing");
    test:assertEquals(result.chunks[0]?.content, ());
    test:assertEquals(result.chunks[1]?.content, "Answer");
    test:assertEquals(result.chunks[1]?.reasoning, ());
}

// ── chatAsStream: tool calls ──────────────────────────────────────────────

@test:Config
function testChatStreamSingleToolCallFragments() returns error? {
    StreamResult result = check chatStream("tools",
            [{name: "getWeather", description: "Gets the weather", parameters: {"type": "object"}}]);
    test:assertEquals(result.err, ());
    test:assertEquals(finalFinishReason(result.chunks), ai:TOOL_CALLS);
    map<ai:ToolCallChunk> calls = joinToolCalls(result.chunks);
    test:assertEquals(calls.length(), 1);
    test:assertEquals(calls["0"], {index: 0, id: "call00001", name: "getWeather", arguments: string `{"city":"CMB"}`});
    // The first fragment carries the id and name; the empty argument string is left out.
    ai:ToolCallChunk[] first = <ai:ToolCallChunk[]>result.chunks[0]?.toolCalls;
    test:assertEquals(first[0], {index: 0, id: "call00001", name: "getWeather"});
}

@test:Config
function testChatStreamParallelToolCalls() returns error? {
    StreamResult result = check chatStream("paralleltools");
    test:assertEquals(result.err, ());
    test:assertEquals(finalFinishReason(result.chunks), ai:TOOL_CALLS);
    map<ai:ToolCallChunk> calls = joinToolCalls(result.chunks);
    test:assertEquals(calls, {
        "0": {index: 0, id: "call00001", name: "getWeather", arguments: string `{"city":"CMB"}`},
        "1": {index: 1, id: "call00002", name: "getTime", arguments: string `{"zone":"IST"}`}
    });
}

@test:Config
function testChatStreamInterleavedParallelToolCalls() returns error? {
    StreamResult result = check chatStream("interleavedtools");
    test:assertEquals(result.err, ());
    map<ai:ToolCallChunk> calls = joinToolCalls(result.chunks);
    test:assertEquals(calls, {
        "0": {index: 0, id: "call00001", name: "getWeather", arguments: string `{"city":"CMB"}`},
        "1": {index: 1, id: "call00002", name: "getTime", arguments: string `{"zone":"IST"}`}
    });
}

@test:Config
function testChatStreamToolCallsSharingAnIndex() returns error? {
    // Different calls that share a wire `index` must not be merged into one.
    StreamResult result = check chatStream("sharedindextools");
    test:assertEquals(result.err, ());
    map<ai:ToolCallChunk> calls = joinToolCalls(result.chunks);
    test:assertEquals(calls, {
        "0": {index: 0, id: "call00001", name: "getWeather", arguments: string `{"city":"CMB"}`},
        "1": {index: 1, id: "call00002", name: "getTime", arguments: string `{"zone":"IST"}`},
        "2": {index: 2, id: "call00003", name: "getDate", arguments: "{}"}
    });
}

@test:Config
function testChatStreamToolCallWithObjectArguments() returns error? {
    StreamResult result = check chatStream("objectargstool");
    test:assertEquals(result.err, ());
    map<ai:ToolCallChunk> calls = joinToolCalls(result.chunks);
    test:assertEquals(calls, {"0": {index: 0, id: "call00001", name: "getWeather", arguments: string `{"city":"CMB"}`}});
}

@test:Config
function testChatStreamWithNullFields() returns error? {
    // Explicit `null`s for absent fields must be read like missing ones.
    StreamResult result = check chatStream("nullfields");
    test:assertEquals(result.err, ());
    test:assertEquals(joinContent(result.chunks), "Hello");
    test:assertEquals(finalFinishReason(result.chunks), ai:TOOL_CALLS);
    map<ai:ToolCallChunk> calls = joinToolCalls(result.chunks);
    test:assertEquals(calls, {"0": {index: 0, id: "call00001", name: "getWeather", arguments: string `{"city":"CMB"}`}});
}

@test:Config
function testChatStreamToolCallsWithoutIndex() returns error? {
    // Two calls in separate chunks, both without an `index`, must not share one.
    StreamResult result = check chatStream("unindexedtools");
    test:assertEquals(result.err, ());
    map<ai:ToolCallChunk> calls = joinToolCalls(result.chunks);
    test:assertEquals(calls, {
        "0": {index: 0, id: "call00001", name: "a", arguments: "{}"},
        "1": {index: 1, id: "call00002", name: "b", arguments: "{}"}
    });
}

@test:Config
function testChatStreamToolCallWithoutId() returns error? {
    StreamResult result = check chatStream("noidtool");
    test:assertEquals(result.err, ());
    ai:ToolCallChunk[] first = <ai:ToolCallChunk[]>result.chunks[0]?.toolCalls;
    string? id = first[0]?.id;
    if id is () {
        test:assertFail("a tool call without an id must get one");
    }
    test:assertTrue(re `[a-zA-Z0-9]{9}`.isFullMatch(id), id);
    // Only the first fragment carries it.
    ai:ToolCallChunk[] second = <ai:ToolCallChunk[]>result.chunks[1]?.toolCalls;
    test:assertEquals(second[0]?.id, ());
    test:assertEquals(joinToolCalls(result.chunks)["0"]?.arguments, "{}");
}

@test:Config
function testChatStreamToolCallsWithStopReason() returns error? {
    // Mistral may end a tool-calling answer with `stop`; judged over the whole stream,
    // the answer called tools.
    StreamResult result = check chatStream("textandtool");
    test:assertEquals(result.err, ());
    test:assertEquals(joinContent(result.chunks), "Let me check.");
    test:assertEquals(finalFinishReason(result.chunks), ai:TOOL_CALLS);
}

// ── chatAsStream: finish reasons ──────────────────────────────────────────

@test:Config {
    dataProvider: finishReasonCases
}
function testChatStreamFinishReason(string wireReason, ai:FinishReason expected) returns error? {
    StreamResult result = check chatStream("finish/" + wireReason);
    test:assertEquals(result.err, ());
    test:assertEquals(joinContent(result.chunks), "partial answer");
    test:assertEquals(result.chunks[result.chunks.length() - 1]?.finishReason, expected);
}

function finishReasonCases() returns [string, ai:FinishReason][] => [
    ["stop", ai:STOP],
    ["length", ai:LENGTH],
    ["model_length", ai:LENGTH],
    ["tool_calls", ai:TOOL_CALLS],
    ["content_filter", ai:CONTENT_FILTER],
    ["some_future_reason", ai:OTHER]
];

@test:Config
function testChatStreamWithoutFinishReason() returns error? {
    // `[DONE]` with no finish reason still gives a final chunk, with `OTHER`.
    StreamResult result = check chatStream("nofinish");
    test:assertEquals(result.err, ());
    test:assertEquals(result.chunks.length(), 2);
    test:assertEquals(result.chunks[1], {role: ai:ASSISTANT, finishReason: ai:OTHER});
}

// ── chatAsStream: how a stream can fail ───────────────────────────────────

@test:Config
function testChatStreamCutOff() returns error? {
    StreamResult result = check chatStream("cutoff");
    // The text received is delivered, then the stream fails: it must not look complete.
    test:assertEquals(joinContent(result.chunks), "Hello");
    ai:Error? err = result.err;
    if err !is ai:LlmConnectionError {
        test:assertFail(string `expected an LlmConnectionError, got ${(typeof err).toString()}`);
    }
    test:assertEquals(err.message(), "The model stream ended before the response was complete");
}

@test:Config
function testChatStreamFinishWithoutDone() returns error? {
    // The finish reason marks the response complete, so a missing `[DONE]` is not a cut-off.
    StreamResult result = check chatStream("nodone");
    test:assertEquals(result.err, ());
    test:assertEquals(joinContent(result.chunks), "Hello");
    test:assertEquals(finalFinishReason(result.chunks), ai:STOP);
}

@test:Config
function testChatStreamErrorEvent() returns error? {
    StreamResult result = check chatStream("errorevent");
    test:assertEquals(joinContent(result.chunks), "partial");
    ai:Error? err = result.err;
    if err !is ai:LlmInvalidResponseError {
        test:assertFail(string `expected an LlmInvalidResponseError, got ${(typeof err).toString()}`);
    }
    test:assertTrue(err.message().includes("Service unavailable, try again"), err.message());
}

@test:Config
function testChatStreamAbortedGeneration() returns error? {
    StreamResult result = check chatStream("aborted");
    test:assertEquals(joinContent(result.chunks), "partial");
    ai:Error? err = result.err;
    if err !is ai:LlmInvalidResponseError {
        test:assertFail(string `expected an LlmInvalidResponseError, got ${(typeof err).toString()}`);
    }
    test:assertEquals(err.message(),
            "The model stopped generating because of an error before the response was complete");
}

@test:Config
function testChatStreamMalformedChunk() returns error? {
    StreamResult result = check chatStream("malformed");
    test:assertEquals(joinContent(result.chunks), "ok");
    ai:Error? err = result.err;
    if err !is ai:LlmInvalidResponseError {
        test:assertFail(string `expected an LlmInvalidResponseError, got ${(typeof err).toString()}`);
    }
    test:assertTrue(err.message().startsWith(
            "Invalid or malformed chunk received from the model while streaming:"), err.message());
}

@test:Config
function testChatStreamErrorInQueryExpression() returns error? {
    // A query expression over the stream gets the same typed error.
    ModelProvider provider = check streamProvider("cutoff");
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check provider->chatAsStream({role: ai:USER, content: "Hi"});
    string text = "";
    ai:Error? err = from ai:ChatMessageChunk chunk in chunks
        do {
            text += chunk?.content ?: "";
        };
    test:assertEquals(text, "Hello");
    test:assertTrue(err is ai:LlmConnectionError, (typeof err).toString());
}

@test:Config
function testChatStreamHttpError() returns error? {
    ModelProvider provider = check streamProvider("ratelimited");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = provider->chatAsStream({role: ai:USER, content: "Hi"});
    if result !is ai:LlmConnectionError {
        test:assertFail("expected the 429 response to be returned as an LlmConnectionError");
    }
    test:assertTrue(result.message().includes("HTTP 429"), result.message());
    test:assertTrue(result.message().includes("Requests rate limit exceeded"), result.message());
}

@test:Config
function testChatStreamConnectionRefused() returns error? {
    ModelProvider provider = check new (API_KEY, MINISTRAL_8B_2410, "http://localhost:1/llm");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = provider->chatAsStream({role: ai:USER, content: "Hi"});
    test:assertTrue(result is ai:LlmConnectionError, "expected an LlmConnectionError and no stream");
}

@test:Config
function testChatStreamNonSseResponse() returns error? {
    ModelProvider provider = check streamProvider("notastream");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = provider->chatAsStream({role: ai:USER, content: "Hi"});
    test:assertTrue(result is ai:LlmInvalidResponseError, "expected a non-SSE response to be returned as an error");
}

@test:Config
function testChatStreamEarlyClose() returns error? {
    ModelProvider provider = check streamProvider("long");
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check provider->chatAsStream({role: ai:USER, content: "Hi"});
    record {|ai:ChatMessageChunk value;|}|ai:Error? first = chunks.next();
    test:assertTrue(first is record {|ai:ChatMessageChunk value;|});
    check chunks.close();
    // Closing again is a no-op, and a closed stream yields nothing more.
    check chunks.close();
    test:assertEquals(chunks.next(), ());
}

@test:Config
function testChatStreamCloseAfterEnd() returns error? {
    ModelProvider provider = check streamProvider("text");
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check provider->chatAsStream({role: ai:USER, content: "Hi"});
    StreamResult result = readAll(chunks);
    test:assertEquals(result.err, ());
    check chunks.close();
    check chunks.close();
}

// ── chatAsStream: the request ─────────────────────────────────────────────

@test:Config
function testChatStreamRequestBody() returns error? {
    ModelProvider provider = check streamProvider("capture");
    ai:ChatMessage[] messages = [
        {role: ai:SYSTEM, content: "Be brief."},
        {role: ai:USER, content: "Weather in Colombo?"}
    ];
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check provider->chatAsStream(messages,
            [{name: "getWeather", description: "Gets the weather", parameters: {"type": "object"}}], "END");
    StreamResult result = readAll(chunks);
    test:assertEquals(result.err, ());

    map<json> request = check getLastStreamRequest().ensureType();
    test:assertEquals(request["stream"], true);
    test:assertEquals(request["model"], MINISTRAL_8B_2410);
    test:assertEquals(request["temperature"], 0.1d);
    test:assertEquals(request["max_tokens"], 100);
    test:assertEquals(request["stop"], "END");
    test:assertEquals(request["messages"], [
        {role: "system", content: "Be brief."},
        {role: "user", content: "Weather in Colombo?"}
    ]);
    json[] tools = check request["tools"].ensureType();
    test:assertEquals(tools.length(), 1);
    map<json> tool = check tools[0].ensureType();
    map<json> fn = check tool["function"].ensureType();
    test:assertEquals(fn["name"], "getWeather");
    test:assertEquals(fn["parameters"], {"type": "object"});
}

// ── generateAsStream ──────────────────────────────────────────────────────

@test:Config
function testGenerateAsStreamText() returns error? {
    ModelProvider provider = check streamProvider("text");
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Say hello`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(err, ());
    test:assertEquals(text, "Hello!");
}

@test:Config
function testGenerateAsStreamSkipsReasoning() returns error? {
    ModelProvider provider = check streamProvider("reasoning");
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Think`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(err, ());
    test:assertEquals(text, "Answer");
}

@test:Config
function testGenerateAsStreamSkipsToolCalls() returns error? {
    ModelProvider provider = check streamProvider("textandtool");
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Check`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(err, ());
    test:assertEquals(text, "Let me check.");
}

@test:Config {
    dataProvider: incompleteAnswerCases
}
function testGenerateAsStreamIncompleteAnswer(string wireReason) returns error? {
    ModelProvider provider = check streamProvider("finish/" + wireReason);
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Tell a story`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(text, "partial answer");
    test:assertTrue(err is ai:LlmInvalidGenerationError, (typeof err).toString());
}

function incompleteAnswerCases() returns string[][] => [["length"], ["model_length"], ["content_filter"]];

@test:Config
function testGenerateAsStreamErrorAfterLength() returns error? {
    ModelProvider provider = check streamProvider("lengththenerror");
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Tell a story`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(text, "partial");
    if err !is ai:LlmInvalidGenerationError {
        test:assertFail(string `expected an LlmInvalidGenerationError, got ${(typeof err).toString()}`);
    }
    test:assertTrue(err.message().includes("Upstream failure"), err.message());
}

@test:Config
function testGenerateAsStreamCutOff() returns error? {
    ModelProvider provider = check streamProvider("cutoff");
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Say hello`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(text, "Hello");
    test:assertTrue(err is ai:LlmConnectionError, (typeof err).toString());
}

@test:Config
function testGenerateAsStreamHttpError() returns error? {
    ModelProvider provider = check streamProvider("ratelimited");
    stream<string, ai:Error?>|ai:Error result = provider->generateAsStream(`Say hello`);
    test:assertTrue(result is ai:LlmConnectionError, "expected the 429 response to be returned as an error");
}

@test:Config
function testGenerateAsStreamSendsImages() returns error? {
    ModelProvider provider = check streamProvider("contentkinds");
    ai:ImageDocument image = {content: "https://example.com/cat.png"};
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Describe ${image} briefly`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(err, ());
    // The image is sent as an image part between the text parts, as `generate` sends it.
    test:assertEquals(text, "text,image_url,text");
}

@test:Config
function testGenerateAsStreamRequestBody() returns error? {
    ModelProvider provider = check streamProvider("capture");
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Say ok`);
    [string, ai:Error?] [text, err] = readText(fragments);
    test:assertEquals(err, ());
    test:assertEquals(text, "ok");
    map<json> request = check getLastStreamRequest().ensureType();
    test:assertEquals(request["stream"], true);
    test:assertEquals(request["max_tokens"], 100);
    // Text only: no `getResults` tool, unlike `generate`.
    test:assertEquals(request["tools"], ());
}
