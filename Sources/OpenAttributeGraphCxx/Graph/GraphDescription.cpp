//
//  GraphDescription.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraphDescription.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include "../Attribute/AttributeSnapshot.hpp"
#include "Profile.hpp"
#include <algorithm>
#include <cstring>

namespace {
// GUESS: values are cut after this many bytes unless the options say otherwise.
constexpr size_t default_truncation_limit = 1024;

const OAG::Graph *described_graph(OAGGraphRef graph) {
    if (graph == nullptr) return nullptr;
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return &graph->context.get_graph();
}

std::vector<OAG::AttributeSnapshot> snapshots(const OAG::Graph *graph, bool include_values, size_t limit) {
    if (limit == 0) limit = default_truncation_limit;
    return OAG::attribute_snapshots(graph, include_values ? limit : 0);
}

// The length of the UTF-8 character that starts at `text[start]`, or zero if none does.
size_t character_length(const std::string &text, size_t start) {
    const auto lead = static_cast<unsigned char>(text[start]);
    if (lead < 0x80) return 1;
    const size_t length = lead >= 0xc2 && lead <= 0xdf ? 2 : lead >= 0xe0 && lead <= 0xef ? 3
        : lead >= 0xf0 && lead <= 0xf4 ? 4 : 0;
    if (length == 0 || start + length > text.size()) return 0;
    for (size_t index = 1; index < length; ++index) {
        if ((static_cast<unsigned char>(text[start + index]) & 0xc0) != 0x80) return 0;
    }
    // Overlong forms, surrogates and what lies beyond Unicode.
    const auto second = static_cast<unsigned char>(text[start + 1]);
    if ((lead == 0xe0 && second < 0xa0) || (lead == 0xed && second > 0x9f) || (lead == 0xf0 && second < 0x90) ||
        (lead == 0xf4 && second > 0x8f)) {
        return 0;
    }
    return length;
}

// Quotes `text` for JSON, which DOT reads too. A name need not be UTF-8, and one bad byte would lose the whole JSON.
void append_quoted(std::string &out, const std::string &text) {
    out += '"';
    for (size_t index = 0; index < text.size(); ++index) {
        const size_t length = character_length(text, index);
        if (length == 0) {
            out += "\xef\xbf\xbd";
            continue;
        }
        if (length > 1) {
            out.append(text, index, length);
            index += length - 1;
            continue;
        }
        const char character = text[index];
        const auto byte = static_cast<unsigned char>(character);
        if (character == '"' || character == '\\') {
            out += '\\';
            out += character;
        } else if (character == '\n') {
            out += "\\n";
        } else if (byte < 0x20) {
            char escaped[8];
            snprintf(escaped, sizeof(escaped), "\\u%04x", byte);
            out += escaped;
        } else {
            out += character;
        }
    }
    out += '"';
}

std::string number(OAGAttribute attribute) {
    return std::to_string(static_cast<uint32_t>(attribute));
}
}

char *OAG::copy_dot_description(const Graph *graph, bool includeValues, size_t valueLimit) {
    std::string nodes;
    std::string edges;
    for (const auto &attribute : snapshots(graph, includeValues, valueLimit)) {
        const std::string id = number(attribute.id);
        std::string label = id + ": " + attribute.valueType;
        if (attribute.value) label += "\n" + *attribute.value;
        nodes += "  _" + id + " [label=";
        append_quoted(nodes, label);
        nodes += "];\n";
        for (OAGAttribute input : attribute.inputs) edges += "  _" + number(input) + " -> _" + id + ";\n";
        if (attribute.source != OAGAttributeNil) {
            edges += "  _" + number(attribute.source) + " -> _" + id + " [style=dashed];\n";
        }
    }
    return strdup(("digraph {\n" + nodes + edges + "}\n").c_str());
}

char *OAG::copy_json_description(const Graph *graph, bool includeValues, size_t valueLimit) {
    const auto attributes = snapshots(graph, includeValues, valueLimit);
    // GUESS: the layout. A graph without attributes is not listed.
    std::vector<const OAG::Graph *> graphs;
    for (const auto &attribute : attributes) {
        if (std::find(graphs.begin(), graphs.end(), attribute.graph) == graphs.end()) graphs.push_back(attribute.graph);
    }
    std::string out = "{\"version\":2,\"graphs\":[";
    for (size_t index = 0; index < graphs.size(); ++index) {
        std::string nodes;
        std::string edges;
        for (const auto &attribute : attributes) {
            if (attribute.graph != graphs[index]) continue;
            const std::string id = number(attribute.id);
            nodes += (nodes.empty() ? "{\"id\":" : ",{\"id\":") + id + ",\"value_type\":";
            append_quoted(nodes, attribute.valueType);
            if (!attribute.bodyType.empty()) {
                nodes += ",\"type\":";
                append_quoted(nodes, attribute.bodyType);
            }
            if (attribute.value) {
                nodes += ",\"value\":";
                append_quoted(nodes, *attribute.value);
            }
            if (attribute.dirty) nodes += ",\"dirty\":true";
            if (attribute.source != OAGAttributeNil) nodes += ",\"source\":" + number(attribute.source);
            nodes += "}";
            for (OAGAttribute input : attribute.inputs) {
                edges += (edges.empty() ? "{\"src\":" : ",{\"src\":") + number(input) + ",\"dst\":" + id + "}";
            }
        }
        out += index == 0 ? "{" : ",{";
        out += "\"id\":" + std::to_string(static_cast<unsigned long>(graphs[index]->id)) + ",\"nodes\":[" + nodes +
            "],\"edges\":[" + edges + "]}";
    }
    out += "],\"profile\":{";
    const auto entries = profile_entries(graph);
    for (const bool mark : {false, true}) {
        out += mark ? "],\"marks\":[" : "\"events\":[";
        const char *separator = "{\"name\":";
        for (const auto &entry : entries) {
            if (entry.mark != mark) continue;
            out += separator;
            separator = ",{\"name\":";
            append_quoted(out, entry.name);
            out += ",\"count\":" + std::to_string(static_cast<unsigned long long>(entry.count)) +
                ",\"duration_ns\":" + std::to_string(static_cast<unsigned long long>(entry.nanoseconds)) + "}";
        }
    }
    out += "]}}";
    return strdup(out.c_str());
}

char *OAG::copy_frame_description(size_t index, const void **bodyMetadata) {
    const auto frames = stack_snapshots();
    if (index >= frames.size()) return nullptr;
    const AttributeSnapshot &frame = frames[index];
    if (bodyMetadata != nullptr) *bodyMetadata = frame.bodyMetadata;
    std::string inputs;
    for (size_t input = 0; input < frame.inputs.size(); ++input) {
        inputs += (inputs.empty() ? "{\"id\":" : ",{\"id\":") + number(frame.inputs[input]) + ",\"changed\":" +
            (frame.changed[input] ? "true}" : "false}");
    }
    return strdup(("{\"node-id\":" + number(frame.id) + ",\"inputs\":[" + inputs + "]}").c_str());
}

char *OAGGraphCopyFrameDescription(size_t index) {
    return OAG::copy_frame_description(index, nullptr);
}

char *OAGGraphCopyDotDescription(OAGGraphRef graph, bool include_values, size_t truncation_limit) {
    return OAG::copy_dot_description(described_graph(graph), include_values, truncation_limit);
}

char *OAGGraphCopyJSONDescription(OAGGraphRef graph, bool include_values, size_t truncation_limit) {
    return OAG::copy_json_description(described_graph(graph), include_values, truncation_limit);
}

char *OAGGraphCopyStackDescription(long max_frames) {
    const auto frames = OAG::stack_snapshots();
    const size_t shown = std::min(frames.size(), static_cast<size_t>(std::max(max_frames, 0l)));
    std::string out;
    for (size_t index = 0; index < shown; ++index) {
        out += "#" + std::to_string(index) + " " + number(frames[index].id) + " " + frames[index].bodyType + " -> " +
            frames[index].valueType + "\n";
    }
    if (shown < frames.size()) out += "... " + std::to_string(frames.size() - shown) + " more\n";
    return strdup(out.c_str());
}

// On Darwin these are in GraphDescription.mm, which unlike this file is Objective-C.
#if !OAG_TARGET_OS_DARWIN
CFTypeRef OAGGraphDescription(OAGGraphRef graph, CFDictionaryRef options) {
    return nullptr;
}

void OAGGraphArchiveJSON(char const * _Nullable name) {}

void OAGGraphArchiveJSON2(char const * _Nullable name, bool exclude_values) {}
#endif
