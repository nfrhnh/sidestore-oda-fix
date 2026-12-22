//
//  macadi_bridge.cpp
//  AnisetteKit
//
//  C bridge around the macOS CoreADI emulator and gzip helper used by the ODA downloader.
//

#include "include/macadi_core.h"

#include <zlib.h>

#include <algorithm>
#include <climits>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "MacADI/core_adi.h"
#include "MacADI/error.h"
#include "anisette_base.h"

struct macadi_handle {
    std::unique_ptr<macadi::CoreAdi> engine;
};

namespace {

void setError(char **out_error, const std::string &message) {
    if (!out_error) return;
    *out_error = static_cast<char *>(std::malloc(message.size() + 1));
    if (!*out_error) return;
    std::memcpy(*out_error, message.c_str(), message.size() + 1);
}

void clearOutput(char **out) {
    if (out) *out = nullptr;
}

template <typename Body>
int32_t runGuarded(char **out_error, Body body) {
    clearOutput(out_error);
    try {
        body();
        return 0;
    } catch (const macadi::AdiError &e) {
        setError(out_error, e.what());
        return e.code();
    } catch (const macadi::NotProvisioned &e) {
        setError(out_error, e.what());
        return ADI_ERR_NOT_PROVISIONED;
    } catch (const macadi::AlreadyProvisioned &e) {
        setError(out_error, e.what());
        return ANISETTE_ERR_MACADI_ALREADY_PROVISIONED;
    } catch (const std::exception &e) {
        setError(out_error, e.what());
        return ANISETTE_ERR_MACADI_ENGINE_FAILED;
    } catch (...) {
        setError(out_error, "unknown macOS CoreADI failure");
        return ANISETTE_ERR_MACADI_ENGINE_FAILED;
    }
}

macadi::CoreAdi *engineFor(macadi_handle *handle) {
    if (!handle || !handle->engine) {
        throw macadi::Error("macOS CoreADI handle is null");
    }
    return handle->engine.get();
}

std::string jsonEscape(const std::string &value) {
    static const char hex[] = "0123456789abcdef";
    std::string out;
    out.reserve(value.size() + 8);
    for (const unsigned char c : value) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    out += "\\u00";
                    out += hex[(c >> 4) & 0xF];
                    out += hex[c & 0xF];
                } else {
                    out += static_cast<char>(c);
                }
        }
    }
    return out;
}

void writeAllocatedString(char **out_json, const std::string &json) {
    if (!out_json) return;
    *out_json = static_cast<char *>(std::malloc(json.size() + 1));
    if (!*out_json) throw macadi::Error("out of memory while building response");
    std::memcpy(*out_json, json.c_str(), json.size() + 1);
}

std::vector<uint8_t> copyVector(const uint8_t *data, size_t len) {
    if (len == 0) return {};
    if (len != 0 && !data) throw macadi::Error("input buffer is null");
    return std::vector<uint8_t>(data, data + len);
}

}  // namespace

extern "C" {

void macadi_free(void *ptr) {
    std::free(ptr);
}

int32_t macadi_open(
    const uint8_t *image,
    size_t image_len,
    uint64_t dispatch_offset,
    macadi_handle **out_handle,
    char **out_error
) {
    if (out_handle) *out_handle = nullptr;
    if (!out_handle || !image || image_len == 0 || dispatch_offset == 0) {
        setError(out_error, "invalid macOS CoreADI open arguments");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }
    return runGuarded(out_error, [&]() {
        auto opened = std::make_unique<macadi_handle>();
        opened->engine = std::make_unique<macadi::CoreAdi>(
            copyVector(image, image_len), dispatch_offset);
        *out_handle = opened.release();
    });
}

void macadi_close(macadi_handle *handle) {
    delete handle;
}

int32_t macadi_set_host_uuid(
    macadi_handle *handle,
    const uint8_t uuid[16],
    char **out_error
) {
    if (!uuid) {
        setError(out_error, "host UUID buffer is null");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }
    return runGuarded(out_error, [&]() {
        engineFor(handle)->setHostUuid(uuid);
    });
}

int32_t macadi_store_put(
    macadi_handle *handle,
    const char *name,
    const uint8_t *data,
    size_t data_len,
    char **out_error
) {
    if (!name) {
        setError(out_error, "store file name is null");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }
    return runGuarded(out_error, [&]() {
        engineFor(handle)->storePut(name, copyVector(data, data_len));
    });
}

int32_t macadi_store_files_json(
    macadi_handle *handle,
    char **out_json,
    char **out_error
) {
    clearOutput(out_json);
    return runGuarded(out_error, [&]() {
        const auto files = engineFor(handle)->storeFiles();
        std::string json = "{\"files\":[";
        for (size_t i = 0; i < files.size(); ++i) {
            if (i != 0) json += ",";
            json += "{\"name\":\"";
            json += jsonEscape(files[i].first);
            json += "\",\"data\":\"";
            json += base64_encode(files[i].second.data(), files[i].second.size());
            json += "\"}";
        }
        json += "]}";
        writeAllocatedString(out_json, json);
    });
}

int32_t macadi_headers_json(
    macadi_handle *handle,
    int64_t ds_id,
    char **out_json,
    char **out_error
) {
    clearOutput(out_json);
    return runGuarded(out_error, [&]() {
        const macadi::Headers headers = engineFor(handle)->headers(ds_id);
        std::string json = "{\"mid\":\"";
        json += base64_encode(headers.mid.data(), headers.mid.size());
        json += "\",\"otp\":\"";
        json += base64_encode(headers.otp.data(), headers.otp.size());
        json += "\",\"routing\":\"";
        json += std::to_string(headers.routing);
        json += "\"}";
        writeAllocatedString(out_json, json);
    });
}

int32_t macadi_provisioning_begin_json(
    macadi_handle *handle,
    int64_t ds_id,
    const uint8_t *spim,
    size_t spim_len,
    char **out_json,
    char **out_error
) {
    clearOutput(out_json);
    if (!spim || spim_len == 0) {
        setError(out_error, "SPIM buffer is empty");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }
    return runGuarded(out_error, [&]() {
        const auto started =
            engineFor(handle)->provisioningBegin(ds_id, copyVector(spim, spim_len));
        std::string json = "{\"cpim\":\"";
        json += base64_encode(started.first.data(), started.first.size());
        json += "\",\"session\":";
        json += std::to_string(started.second);
        json += "}";
        writeAllocatedString(out_json, json);
    });
}

int32_t macadi_provisioning_finish(
    macadi_handle *handle,
    int64_t ds_id,
    uint32_t session,
    const uint8_t *ptm,
    size_t ptm_len,
    const uint8_t *tk,
    size_t tk_len,
    uint64_t routing,
    char **out_error
) {
    if ((!ptm && ptm_len != 0) || (!tk && tk_len != 0)) {
        setError(out_error, "PTM/TK buffer is null");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }
    return runGuarded(out_error, [&]() {
        engineFor(handle)->provisioningFinish(
            ds_id, session, copyVector(ptm, ptm_len), copyVector(tk, tk_len), routing);
    });
}

int32_t macadi_provisioning_end(
    macadi_handle *handle,
    int64_t ds_id,
    uint32_t session,
    const uint8_t *ptm,
    size_t ptm_len,
    const uint8_t *tk,
    size_t tk_len,
    char **out_error
) {
    if ((!ptm && ptm_len != 0) || (!tk && tk_len != 0)) {
        setError(out_error, "PTM/TK buffer is null");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }
    return runGuarded(out_error, [&]() {
        engineFor(handle)->provisioningEnd(
            ds_id, session, copyVector(ptm, ptm_len), copyVector(tk, tk_len));
    });
}

int32_t macadi_session_destroy(
    macadi_handle *handle,
    uint32_t session,
    char **out_error
) {
    return runGuarded(out_error, [&]() {
        engineFor(handle)->provisioningDestroy(session);
    });
}

int32_t macadi_sync_json(
    macadi_handle *handle,
    int64_t ds_id,
    const uint8_t *sim,
    size_t sim_len,
    char **out_json,
    char **out_error
) {
    clearOutput(out_json);
    if (!sim || sim_len == 0) {
        setError(out_error, "SIM buffer is empty");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }
    return runGuarded(out_error, [&]() {
        const auto synced =
            engineFor(handle)->sync(ds_id, copyVector(sim, sim_len));
        std::string json = "{\"mid\":\"";
        json += base64_encode(synced.first.data(), synced.first.size());
        json += "\",\"srm\":\"";
        json += base64_encode(synced.second.data(), synced.second.size());
        json += "\"}";
        writeAllocatedString(out_json, json);
    });
}

int32_t macadi_update_routing(
    macadi_handle *handle,
    int64_t ds_id,
    uint64_t routing,
    char **out_error
) {
    return runGuarded(out_error, [&]() {
        engineFor(handle)->updateRouting(ds_id, routing);
    });
}

int32_t macadi_gunzip(
    const uint8_t *source,
    size_t source_len,
    size_t max_output,
    uint8_t **out_data,
    size_t *out_len,
    char **out_error
) {
    if (out_data) *out_data = nullptr;
    if (out_len) *out_len = 0;
    if (!source || source_len == 0 || source_len > UINT_MAX ||
        !out_data || !out_len || max_output == 0) {
        setError(out_error, "invalid gzip arguments");
        return ANISETTE_ERR_INVALID_ARGUMENT;
    }

    return runGuarded(out_error, [&]() {
        z_stream stream{};
        stream.next_in = const_cast<Bytef *>(source);
        stream.avail_in = static_cast<uInt>(source_len);

        const int init = inflateInit2(&stream, MAX_WBITS + 16);
        if (init != Z_OK) {
            throw macadi::Error("zlib inflateInit2 failed");
        }

        std::vector<uint8_t> output;
        output.reserve(std::min<size_t>(max_output, 6u * 1024u * 1024u));
        uint8_t chunk[64 * 1024];
        int status = Z_OK;

        try {
            do {
                stream.next_out = chunk;
                stream.avail_out = sizeof(chunk);
                status = inflate(&stream, Z_NO_FLUSH);
                if (status != Z_OK && status != Z_STREAM_END) {
                    const char *detail = stream.msg ? stream.msg : zError(status);
                    throw macadi::Error(std::string("zlib inflate failed: ") +
                                        (detail ? detail : "unknown error"));
                }

                const size_t produced = sizeof(chunk) - stream.avail_out;
                if (produced > max_output - output.size()) {
                    throw macadi::Error("decompressed payload exceeds the configured limit");
                }
                output.insert(output.end(), chunk, chunk + produced);

                if (status == Z_OK && stream.avail_in == 0 && produced == 0) {
                    throw macadi::Error("truncated gzip stream");
                }
            } while (status != Z_STREAM_END);

            if (stream.avail_in != 0) {
                throw macadi::Error("trailing bytes after the gzip stream");
            }
        } catch (...) {
            inflateEnd(&stream);
            throw;
        }
        inflateEnd(&stream);

        if (output.empty()) {
            *out_data = nullptr;
            *out_len = 0;
            return;
        }
        auto *buffer = static_cast<uint8_t *>(std::malloc(output.size()));
        if (!buffer) {
            throw macadi::Error("out of memory while decompressing payload");
        }
        std::memcpy(buffer, output.data(), output.size());
        *out_data = buffer;
        *out_len = output.size();
    });
}

}  // extern "C"
