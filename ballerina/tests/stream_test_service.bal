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

import ballerina/http;

// The request body last received by the `capture` resource.
isolated json lastStreamRequest = ();

# Returns the request body last received by the `capture` resource.
#
# + return - The request body
isolated function getLastStreamRequest() returns json {
    lock {
        return lastStreamRequest.clone();
    }
}

# Mock Mistral AI chat completions endpoint for the streaming tests. Each resource
# replays a fixed Server-Sent Event script, so the wire shapes the provider must
# handle can be tested deterministically.
service /llm on new http:Listener(8081) {

    # A plain text completion. The first delta carries the role and an empty
    # content string, as Mistral sends it; the terminal chunk carries
    # `finish_reason` and `usage`.
    #
    # + return - The SSE response
    resource function post text/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"role": "assistant", "content": ""}, ()),
            chunkData({"content": "Hel"}, ()),
            chunkData({"content": "lo"}, ()),
            string `{"id":"c1","model":"m","choices":[{"index":0,"delta":{"content":"!"},` +
                string `"finish_reason":"stop"}],"usage":{"prompt_tokens":7,"completion_tokens":3,` +
                string `"total_tokens":10}}`,
            DONE_SENTINEL
        ]);
    }

    # Records the request body, then answers with a short text completion.
    #
    # + payload - The request body
    # + return - The SSE response
    resource function post capture/chat/completions(@http:Payload json payload) returns http:Response {
        lock {
            lastStreamRequest = payload.clone();
        }
        return sseResponse([chunkData({"content": "ok"}, "stop"), DONE_SENTINEL]);
    }

    # Answers with the kinds of content parts the request's user message had, so a
    # test can check that images and documents reached the request.
    #
    # + payload - The request body
    # + return - The SSE response
    resource function post contentkinds/chat/completions(@http:Payload json payload) returns http:Response|error {
        json[] messages = check payload.messages.ensureType();
        map<json> message = check messages[0].ensureType();
        json[] parts = check message["content"].ensureType();
        string[] kinds = [];
        foreach json part in parts {
            map<json> partMap = check part.ensureType();
            string kind = check partMap["type"].ensureType();
            // A part keeps its data under a key named after its type, such as `image_url`.
            kinds.push(partMap.hasKey(kind) ? kind : kind + " without an " + kind + " key");
        }
        return sseResponse([chunkData({"content": string:'join(",", ...kinds)}, "stop"), DONE_SENTINEL]);
    }

    # Text ending with the given Mistral finish reason.
    #
    # + reason - The finish reason to send
    # + return - The SSE response
    resource function post finish/[string reason]/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"content": "partial"}, ()),
            chunkData({"content": " answer"}, reason),
            DONE_SENTINEL
        ]);
    }

    # Text, then `[DONE]` without any chunk carrying a finish reason.
    #
    # + return - The SSE response
    resource function post nofinish/chat/completions() returns http:Response {
        return sseResponse([chunkData({"content": "hi"}, ()), DONE_SENTINEL]);
    }

    # The stream is cut off: text, but neither a finish reason nor `[DONE]`.
    #
    # + return - The SSE response
    resource function post cutoff/chat/completions() returns http:Response {
        return sseResponse([chunkData({"content": "Hel"}, ()), chunkData({"content": "lo"}, ())]);
    }

    # A finish reason, but the stream ends without `[DONE]`.
    #
    # + return - The SSE response
    resource function post nodone/chat/completions() returns http:Response {
        return sseResponse([chunkData({"content": "Hello"}, "stop")]);
    }

    # A reasoning model (`magistral-*`) streaming `thinking` fragments alongside text.
    #
    # + return - The SSE response
    resource function post reasoning/chat/completions() returns http:Response {
        return sseResponse([
            string `{"id":"c1","model":"magistral-small-latest","choices":[{"index":0,"delta":` +
                string `{"content":[{"type":"thinking","thinking":[{"type":"text","text":"weighing"}]}]}}]}`,
            string `{"id":"c1","model":"magistral-small-latest","choices":[{"index":0,"delta":` +
                string `{"content":[{"type":"text","text":"Answer"}]},"finish_reason":"stop"}]}`,
            DONE_SENTINEL
        ]);
    }

    # One tool call streamed as fragments: the name on the first chunk, argument
    # fragments after it. The later fragments have no `index` and no `id`.
    #
    # + return - The SSE response
    resource function post tools/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({
                "tool_calls": [
                    {"index": 0, "id": "call00001", "type": "function", "function": {"name": "getWeather", "arguments": ""}}
                ]
            }, ()),
            chunkData({"tool_calls": [{"function": {"arguments": string `{"city":`}}]}, ()),
            chunkData({"tool_calls": [{"function": {"arguments": string `"CMB"}`}}]}, "tool_calls"),
            DONE_SENTINEL
        ]);
    }

    # Two parallel tool calls in one delta, each whole, as Mistral sends them.
    #
    # + return - The SSE response
    resource function post paralleltools/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({
                "tool_calls": [
                    {"index": 0, "id": "call00001", "function": {"name": "getWeather", "arguments": string `{"city":"CMB"}`}},
                    {"index": 1, "id": "call00002", "function": {"name": "getTime", "arguments": string `{"zone":"IST"}`}}
                ]
            }, ()),
            chunkData({}, "tool_calls"),
            DONE_SENTINEL
        ]);
    }

    # Two parallel tool calls in one delta that both carry `index: 0`, which Mistral's
    # schema allows because `index` defaults to 0. The second call continues in a
    # later fragment that again has `index: 0` and no id.
    #
    # + return - The SSE response
    resource function post sharedindextools/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({
                "tool_calls": [
                    {"index": 0, "id": "call00001", "function": {"name": "getWeather", "arguments": string `{"city":"CMB"}`}},
                    {"index": 0, "id": "call00002", "function": {"name": "getTime", "arguments": string `{"zone":`}}
                ]
            }, ()),
            chunkData({"tool_calls": [{"index": 0, "function": {"arguments": string `"IST"}`}}]}, ()),
            chunkData({"tool_calls": [{"index": 1, "id": "call00003", "function": {"name": "getDate", "arguments": "{}"}}]}, ()),
            chunkData({}, "tool_calls"),
            DONE_SENTINEL
        ]);
    }

    # A tool call whose arguments arrive as a JSON object rather than a string.
    #
    # + return - The SSE response
    resource function post objectargstool/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({
                "tool_calls": [{"index": 0, "id": "call00001", "function": {"name": "getWeather", "arguments": {"city": "CMB"}}}]
            }, ()),
            chunkData({}, "tool_calls"),
            DONE_SENTINEL
        ]);
    }

    # Chunks from a Mistral-compatible endpoint that sends explicit `null`s for absent
    # fields: `usage` on every non-final chunk, and the id, type and name of a tool-call
    # continuation fragment.
    #
    # + return - The SSE response
    resource function post nullfields/chat/completions() returns http:Response {
        json[] chunks = [
            {id: "c1", 'object: (), created: (), model: "m", usage: (),
                choices: [{index: (), delta: {role: "assistant", content: "Hel"}, finish_reason: ()}]},
            {id: "c1", model: "m", usage: (), choices: [{index: 0, delta: (), finish_reason: ()}]},
            {id: "c1", model: "m", usage: (), choices: [{index: 0, delta: {content: [{'type: "text", text: "lo"},
                {'type: (), text: (), thinking: ()}]}, finish_reason: ()}]},
            {id: "c1", model: "m", usage: (), choices: [{index: 0, delta: {tool_calls: [{index: 0, id: "call00001",
                'type: "function", 'function: {name: "getWeather", arguments: ()}}]}, finish_reason: ()}]},
            {id: (), model: (), usage: (), choices: [{index: 0, delta: {tool_calls: [{index: 0, id: (), 'type: (),
                'function: {name: (), arguments: string `{"city":"CMB"}`}}]}, finish_reason: ()}]},
            {id: "c1", model: "m", choices: (), usage: {prompt_tokens: 5, completion_tokens: (), total_tokens: ()}},
            {id: "c1", model: "m", usage: {prompt_tokens: 5, completion_tokens: 3, total_tokens: 8},
                choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
        ];
        return sseResponse([...from json chunk in chunks select chunk.toJsonString(), DONE_SENTINEL]);
    }

    # Two parallel tool calls whose arguments are split across events, interleaved by `index`.
    #
    # + return - The SSE response
    resource function post interleavedtools/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"tool_calls": [{"index": 0, "id": "call00001", "function": {"name": "getWeather"}}]}, ()),
            chunkData({"tool_calls": [{"index": 1, "id": "call00002", "function": {"name": "getTime"}}]}, ()),
            chunkData({"tool_calls": [{"index": 0, "function": {"arguments": string `{"city":`}}]}, ()),
            chunkData({"tool_calls": [{"index": 1, "function": {"arguments": string `{"zone":`}}]}, ()),
            chunkData({"tool_calls": [{"index": 0, "function": {"arguments": string `"CMB"}`}}]}, ()),
            chunkData({"tool_calls": [{"index": 1, "function": {"arguments": string `"IST"}`}}]}, ()),
            chunkData({}, "tool_calls"),
            DONE_SENTINEL
        ]);
    }

    # Two tool calls in separate chunks, neither with an `index`.
    #
    # + return - The SSE response
    resource function post unindexedtools/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"tool_calls": [{"id": "call00001", "function": {"name": "a", "arguments": "{}"}}]}, ()),
            chunkData({"tool_calls": [{"id": "call00002", "function": {"name": "b", "arguments": "{}"}}]}, "tool_calls"),
            DONE_SENTINEL
        ]);
    }

    # A tool call without an id.
    #
    # + return - The SSE response
    resource function post noidtool/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"tool_calls": [{"index": 0, "function": {"name": "getWeather", "arguments": "{"}}]}, ()),
            chunkData({"tool_calls": [{"index": 0, "function": {"arguments": "}"}}]}, "tool_calls"),
            DONE_SENTINEL
        ]);
    }

    # Text, then a tool call, ending with `stop` rather than `tool_calls`.
    #
    # + return - The SSE response
    resource function post textandtool/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"content": "Let me check."}, ()),
            chunkData({"tool_calls": [{"index": 0, "id": "call00001", "function": {"name": "a", "arguments": "{}"}}]}, ()),
            chunkData({}, "stop"),
            DONE_SENTINEL
        ]);
    }

    # The model aborts mid-generation with the `error` finish reason.
    #
    # + return - The SSE response
    resource function post aborted/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"content": "partial"}, ()),
            chunkData({}, "error"),
            DONE_SENTINEL
        ]);
    }

    # An error event in the middle of the stream.
    #
    # + return - The SSE response
    resource function post errorevent/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"content": "partial"}, ()),
            string `{"object":"error","message":"Service unavailable, try again","type":"internal_error","code":"3000"}`
        ]);
    }

    # The model stops at its token limit and then reports an error.
    #
    # + return - The SSE response
    resource function post lengththenerror/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"content": "partial"}, "length"),
            string `{"object":"error","message":"Upstream failure","type":"internal_error"}`
        ]);
    }

    # A payload that is not valid JSON, in the middle of an otherwise fine stream.
    #
    # + return - The SSE response
    resource function post malformed/chat/completions() returns http:Response {
        return sseResponse([
            chunkData({"content": "ok"}, ()),
            "{not json}",
            DONE_SENTINEL
        ]);
    }

    # A long answer, for closing the stream early.
    #
    # + return - The SSE response
    resource function post long/chat/completions() returns http:Response {
        string[] payloads = [];
        foreach int i in 0 ..< 50 {
            payloads.push(chunkData({"content": string `word${i} `}, ()));
        }
        payloads.push(chunkData({}, "stop"), DONE_SENTINEL);
        return sseResponse(payloads);
    }

    # A non-2xx response, which arrives as a JSON error body rather than an SSE stream.
    #
    # + return - The error response
    resource function post ratelimited/chat/completions() returns http:Response {
        http:Response response = new;
        response.statusCode = http:STATUS_TOO_MANY_REQUESTS;
        response.setJsonPayload({message: "Requests rate limit exceeded", request_id: "req-1"});
        return response;
    }

    # A 200 response that is not an event stream at all.
    #
    # + return - The JSON response
    resource function post notastream/chat/completions() returns http:Response {
        http:Response response = new;
        response.setJsonPayload({id: "c1", choices: []});
        return response;
    }
}

# Builds a chunk payload with a single choice carrying the given delta.
#
# + delta - The delta object of the choice
# + finishReason - The finish reason, or `()` for a non-terminal chunk
# + return - The serialized chunk
isolated function chunkData(map<json> delta, string? finishReason) returns string {
    json chunk = {
        id: "c1",
        model: "m",
        choices: [{index: 0, delta, finish_reason: finishReason}]
    };
    return chunk.toJsonString();
}

# Wraps the given `data:` payloads in a Server-Sent Event response.
#
# + payloads - The payload of each event, in order
# + return - The mock SSE response
isolated function sseResponse(string[] payloads) returns http:Response {
    http:Response response = new;
    string body = "";
    foreach string payload in payloads {
        body += string `data: ${payload}${"\n\n"}`;
    }
    response.setTextPayload(body, "text/event-stream");
    return response;
}
