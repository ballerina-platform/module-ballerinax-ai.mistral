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
import ballerina/ai.observe;
import ballerina/http;
import ballerina/test;

# A span that records what the iterator reports to it.
isolated class FakeSpan {
    private string[] events = [];

    public isolated function addResponseId(string|int id) {
        self.addEvent(string `id:${id}`);
    }

    public isolated function addResponseModel(string modelName) {
        self.addEvent(string `model:${modelName}`);
    }

    public isolated function addInputTokenCount(int count) {
        self.addEvent(string `inputTokens:${count}`);
    }

    public isolated function addOutputTokenCount(int count) {
        self.addEvent(string `outputTokens:${count}`);
    }

    public isolated function addFinishReason(string|string[] reason) {
        self.addEvent(string `finishReason:${reason.toString()}`);
    }

    public isolated function addOutputType(observe:OutputType outputType) {
        self.addEvent(string `outputType:${outputType}`);
    }

    public isolated function addOutputMessages(json messages) {
        self.addEvent(string `output:${messages.toJsonString()}`);
    }

    public isolated function close(error? err = ()) {
        self.addEvent(err is error ? string `close:${err.message()}` : "close");
    }

    isolated function addEvent(string event) {
        lock {
            self.events.push(event);
        }
    }

    isolated function getEvents() returns string[] {
        lock {
            return self.events.clone();
        }
    }
}

# An SSE event stream that replays the given payloads, then ends or fails, and
# counts how often it is closed.
class FakeEventStream {
    private final string[] payloads;
    private final error? endError;
    private int position = 0;
    int closeCount = 0;

    isolated function init(string[] payloads, error? endError = ()) {
        self.payloads = payloads;
        self.endError = endError;
    }

    public isolated function next() returns record {|http:SseEvent value;|}|error? {
        if self.position < self.payloads.length() {
            string data = self.payloads[self.position];
            self.position += 1;
            return {value: {data}};
        }
        return self.endError;
    }

    public isolated function close() returns error? {
        self.closeCount += 1;
    }
}

# Builds an iterator over the given payloads.
#
# + payloads - The `data` of each event
# + span - The span to report to
# + recordOutput - Whether to record the output messages
# + endError - The error the event stream ends with, if any
# + return - The iterator, its chunk stream and its event stream
isolated function newIterator(string[] payloads, FakeSpan span, boolean recordOutput = true, error? endError = ())
        returns [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] {
    FakeEventStream events = new (payloads, endError);
    MistralChunkIterator iterator = new (new stream<http:SseEvent, error?>(events), span, recordOutput);
    return [iterator, new stream<ai:ChatMessageChunk, ai:Error?>(iterator), events];
}

@test:Config
function testIteratorRecordsResponseOnSpan() {
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [iterator, chunks, events] =
        newIterator([
            chunkData({"role": "assistant", "content": "Hel"}, ()),
            string `{"id":"c1","model":"m","choices":[{"index":0,"delta":{"content":"lo"},` +
                string `"finish_reason":"stop"}],"usage":{"prompt_tokens":7,"completion_tokens":3}}`,
            DONE_SENTINEL
        ], span);
    StreamResult result = readAll(chunks);
    test:assertEquals(result.err, ());
    test:assertEquals(iterator.outputMessage(), {role: ai:ASSISTANT, content: "Hello", toolCalls: ()});
    test:assertEquals(span.getEvents(), [
        "id:c1",
        "model:m",
        "inputTokens:7",
        "outputTokens:3",
        "finishReason:stop",
        "outputType:text",
        string `output:{"role":"assistant", "content":"Hello", "toolCalls":null}`,
        "close"
    ]);
    test:assertEquals(events.closeCount, 1);
}

@test:Config
function testIteratorRecordsRawFinishReason() {
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [_, chunks, _] =
        newIterator([chunkData({"content": "x"}, "some_future_reason"), DONE_SENTINEL], span);
    StreamResult result = readAll(chunks);
    test:assertEquals(result.chunks[0]?.finishReason, ai:OTHER);
    test:assertTrue(span.getEvents().indexOf("finishReason:some_future_reason") !is (), span.getEvents().toString());
}

@test:Config
function testIteratorRecordsToolCallsOnSpan() {
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [iterator, chunks, _] =
        newIterator([
            chunkData({"tool_calls": [{"index": 0, "id": "call00001", "function": {"name": "getWeather"}}]}, ()),
            chunkData({"tool_calls": [{"index": 1, "id": "call00002", "function": {"name": "getTime"}}]}, ()),
            chunkData({"tool_calls": [{"index": 0, "function": {"arguments": string `{"city":"CMB"}`}}]}, ()),
            chunkData({"tool_calls": [{"index": 1, "function": {"arguments": string `{"zone":"IST"}`}}]}, "tool_calls"),
            DONE_SENTINEL
        ], span);
    StreamResult result = readAll(chunks);
    test:assertEquals(result.err, ());
    test:assertEquals(iterator.outputMessage(), {
        role: ai:ASSISTANT,
        content: (),
        toolCalls: [
            {name: "getWeather", arguments: {"city": "CMB"}, id: "call00001"},
            {name: "getTime", arguments: {"zone": "IST"}, id: "call00002"}
        ]
    });
}

@test:Config
function testIteratorWithoutTracingKeepsNoOutput() {
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [iterator, chunks, _] =
        newIterator([chunkData({"content": "Hello"}, "stop"), DONE_SENTINEL], span, recordOutput = false);
    StreamResult result = readAll(chunks);
    test:assertEquals(joinContent(result.chunks), "Hello");
    test:assertEquals(iterator.outputMessage(), ());
    foreach string event in span.getEvents() {
        test:assertFalse(event.startsWith("output"), event);
    }
}

@test:Config
function testIteratorClosesSpanWithStreamError() {
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [_, chunks, events] =
        newIterator([chunkData({"content": "Hel"}, ())], span);
    StreamResult result = readAll(chunks);
    test:assertTrue(result.err is ai:LlmConnectionError);
    string[] spanEvents = span.getEvents();
    test:assertEquals(spanEvents[spanEvents.length() - 1],
            "close:The model stream ended before the response was complete");
    test:assertEquals(events.closeCount, 1);
    // Closing after the stream failed does nothing more.
    test:assertEquals(chunks.close(), ());
    test:assertEquals(span.getEvents().length(), spanEvents.length());
    test:assertEquals(events.closeCount, 1);
}

@test:Config
function testIteratorReadErrorBeforeCompletion() {
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [_, chunks, _] =
        newIterator([chunkData({"content": "Hel"}, ())], span, endError = error("connection reset"));
    StreamResult result = readAll(chunks);
    test:assertEquals(joinContent(result.chunks), "Hel");
    ai:Error? err = result.err;
    if err !is ai:LlmConnectionError {
        test:assertFail(string `expected an LlmConnectionError, got ${(typeof err).toString()}`);
    }
    test:assertTrue(err.message().includes("connection reset"), err.message());
}

@test:Config
function testIteratorReadErrorAfterCompletion() {
    // Every chunk was delivered, so a failure reading the tail of the stream is not an error.
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [_, chunks, events] =
        newIterator([chunkData({"content": "Hello"}, "stop")], span, endError = error("connection reset"));
    StreamResult result = readAll(chunks);
    test:assertEquals(result.err, ());
    test:assertEquals(joinContent(result.chunks), "Hello");
    string[] spanEvents = span.getEvents();
    test:assertEquals(spanEvents[spanEvents.length() - 1], "close");
    test:assertEquals(events.closeCount, 1);
}

@test:Config
function testIteratorEarlyCloseClosesSpanOnce() returns error? {
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [_, chunks, events] =
        newIterator([chunkData({"content": "Hel"}, ()), chunkData({"content": "lo"}, "stop"), DONE_SENTINEL], span);
    record {|ai:ChatMessageChunk value;|}|ai:Error? first = chunks.next();
    test:assertTrue(first is record {|ai:ChatMessageChunk value;|});
    check chunks.close();
    check chunks.close();
    test:assertEquals(chunks.next(), ());
    // The answer received before the close is still recorded.
    string[] spanEvents = span.getEvents();
    test:assertEquals(spanEvents.filter(event => event.startsWith("close")), ["close"]);
    test:assertTrue(spanEvents.indexOf(string `output:{"role":"assistant", "content":"Hel", "toolCalls":null}`) !is (),
            spanEvents.toString());
    test:assertEquals(events.closeCount, 1);
}

@test:Config
function testIteratorWithRecordedMagistralReasoning() {
    // Events recorded from magistral-small-latest with `reasoning_effort: "high"` (only the
    // padding field `p` removed). The chunk that ends the thinking carries an empty `thinking`
    // part and the first answer text together.
    FakeSpan span = new;
    [MistralChunkIterator, stream<ai:ChatMessageChunk, ai:Error?>, FakeEventStream] [_, chunks, _] =
        newIterator([
            string `{"id":"7274b2e5f1244ce4a04897f0915e727b","object":"chat.completion.chunk","created":1797871856,"model":"magistral-small-latest","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}`,
            string `{"id":"7274b2e5f1244ce4a04897f0915e727b","object":"chat.completion.chunk","created":1797871856,"model":"magistral-small-latest","choices":[{"index":0,"delta":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"Okay, I"}]}]},"finish_reason":null}]}`,
            string `{"id":"7274b2e5f1244ce4a04897f0915e727b","object":"chat.completion.chunk","created":1797871856,"model":"magistral-small-latest","choices":[{"index":0,"delta":{"content":[{"type":"thinking","thinking":[{"type":"text","text":" = 13"}]}]},"finish_reason":null}]}`,
            string `{"id":"7274b2e5f1244ce4a04897f0915e727b","object":"chat.completion.chunk","created":1797871856,"model":"magistral-small-latest","choices":[{"index":0,"delta":{"content":[{"type":"thinking","thinking":[]},{"type":"text","text":"No"}]},"finish_reason":null}]}`,
            string `{"id":"7274b2e5f1244ce4a04897f0915e727b","object":"chat.completion.chunk","created":1797871856,"model":"magistral-small-latest","choices":[{"index":0,"delta":{"content":""},"finish_reason":"stop"}],"usage":{"prompt_tokens":34,"total_tokens":517,"completion_tokens":483,"prompt_tokens_details":{"cached_tokens":0},"completion_tokens_details":{"reasoning_tokens":479},"service_tier":"standard"}}`,
            DONE_SENTINEL
        ], span);
    StreamResult result = readAll(chunks);
    test:assertEquals(result.err, ());
    string reasoning = string:'join("", ...from ai:ChatMessageChunk chunk in result.chunks
        let string? part = chunk?.reasoning
        where part is string
        select part);
    test:assertEquals(reasoning, "Okay, I = 13");
    test:assertEquals(joinContent(result.chunks), "No");
    test:assertEquals(finalFinishReason(result.chunks), ai:STOP);
    test:assertTrue(span.getEvents().indexOf("outputTokens:483") !is (), span.getEvents().toString());
}
