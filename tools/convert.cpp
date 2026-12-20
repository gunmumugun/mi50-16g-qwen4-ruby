#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <algorithm>
#include <stdexcept>
#include <sys/stat.h>

extern "C" {
#include "ggml.h"
void dequantize_row_q4_0(const void *, float *, int64_t);
void dequantize_row_q8_0(const void * x, float * y, int64_t k);
void dequantize_row_q6_K(const void * x, float * y, int64_t k);
}

static uint64_t align_up(uint64_t x, uint64_t a) { return (x + a - 1) & ~(a - 1); }

struct TInfo {
    std::string name;
    uint32_t nd = 0;
    uint64_t ne[4] = {1, 1, 1, 1};
    uint32_t type = 0;
    uint32_t new_type = 0;
    uint64_t old_off = 0;
    uint64_t new_off = 0;
    uint64_t old_bytes = 0;
    uint64_t new_bytes = 0;
    int64_t numel() const {
        int64_t n = 1;
        for (uint32_t i = 0; i < nd; ++i) n *= (int64_t) ne[i];
        return n;
    }
};

static uint64_t read_u64(FILE * f) {
    uint64_t v = 0;
    if (fread(&v, 8, 1, f) != 1) throw std::runtime_error("eof u64");
    return v;
}
static uint32_t read_u32(FILE * f) {
    uint32_t v = 0;
    if (fread(&v, 4, 1, f) != 1) throw std::runtime_error("eof u32");
    return v;
}
static std::string read_str(FILE * f) {
    uint64_t n = read_u64(f);
    std::string s(n, '\0');
    if (n && fread(&s[0], 1, n, f) != n) throw std::runtime_error("eof str");
    return s;
}
static void skip_val(FILE * f, uint32_t t, uint64_t & align_out, bool is_align) {
    if (t == 8) { (void) read_str(f); return; }
    auto r1 = [&]() { uint8_t v; if (fread(&v,1,1,f)!=1) throw std::runtime_error("eof"); return v; };
    auto r2 = [&]() { uint16_t v; if (fread(&v,2,1,f)!=1) throw std::runtime_error("eof"); return v; };
    auto r4 = [&]() { uint32_t v; if (fread(&v,4,1,f)!=1) throw std::runtime_error("eof"); return v; };
    auto r8 = [&]() { uint64_t v; if (fread(&v,8,1,f)!=1) throw std::runtime_error("eof"); return v; };
    switch (t) {
        case 0: case 1: case 7: r1(); break;
        case 2: case 3: r2(); break;
        case 4: { uint32_t v = r4(); if (is_align) align_out = v; break; }
        case 5: case 6: r4(); break;
        case 10: { uint64_t v = r8(); if (is_align) align_out = v; break; }
        case 11: case 12: r8(); break;
        case 9: {
            uint32_t et = read_u32(f);
            uint64_t cnt = read_u64(f);
            for (uint64_t i = 0; i < cnt; ++i) {
                uint64_t dummy = 0;
                skip_val(f, et, dummy, false);
            }
            break;
        }
        default: throw std::runtime_error("unknown kv type " + std::to_string(t));
    }
}

static uint64_t tensor_bytes(uint32_t type, int64_t numel) {
    const auto t = (enum ggml_type) type;
    const int64_t bs = ggml_blck_size(t);
    const size_t ts = ggml_type_size(t);
    if (bs <= 0 || ts == 0 || numel % bs != 0)
        throw std::runtime_error("bad tensor shape/type " + std::to_string(type));
    return (uint64_t) (numel / bs) * ts;
}

static bool has_suffix(const std::string & s, const std::string & suf) {
    return s.size() >= suf.size() && s.compare(s.size() - suf.size(), suf.size(), suf) == 0;
}

static uint32_t target_type(const TInfo & t) {
    if (t.nd < 2) return t.type;
    const std::string & n = t.name;
    int il = -1;
    if (n.rfind("blk.", 0) == 0) {
        size_t dot = n.find('.', 4);
        if (dot != std::string::npos) il = std::stoi(n.substr(4, dot - 4));
    }
    if (il == 40 && t.type == GGML_TYPE_Q4_0 && t.ne[0] % 256 == 0 &&
        (n == "blk.40.ffn_gate_exps.weight" || n == "blk.40.ffn_up_exps.weight" ||
         n == "blk.40.ffn_down_exps.weight")) return GGML_TYPE_Q4_K;
    if (t.type == GGML_TYPE_BF16) {
        if (has_suffix(n, "indexer.q_proj.weight") || has_suffix(n, "indexer.k_proj.weight")) {
            return (t.ne[0] % 32 == 0) ? GGML_TYPE_Q8_0 : t.type;
        }
        if (has_suffix(n, "hc_ffn_down_inject.weight") || has_suffix(n, "hc_ffn_up.weight") ||
            n == "output_hc_down.weight" || n == "output_hc_up.weight" ||
            has_suffix(n, "nextn.hc_head_down.weight") || has_suffix(n, "nextn.hc_head_up.weight")) {
            return (t.ne[0] % 256 == 0) ? GGML_TYPE_Q6_K : t.type;
        }
        return t.type;
    }
    if (t.type == GGML_TYPE_Q8_0) {
        // Keep token_embd, attn_k, attn_v, ple_key, ple_value, and MTP blk.40 intact in Q8_0.
        if (n == "output.weight") return (t.ne[0] % 256 == 0) ? GGML_TYPE_Q6_K : t.type;
        if (il >= 0 && il < 40) {
            if (has_suffix(n, "attn_qkv_gate.weight") ||
                has_suffix(n, "ssm_out.weight") ||
                has_suffix(n, "attn_q.weight") ||
                has_suffix(n, "attn_output.weight") ||
                has_suffix(n, "hc_attn_down_inject.weight") ||
                has_suffix(n, "hc_attn_up.weight") ||
                has_suffix(n, "ffn_down_shexp.weight") ||
                has_suffix(n, "ffn_gate_shexp.weight") ||
                has_suffix(n, "ffn_up_shexp.weight")) {
                return (t.ne[0] % 256 == 0) ? GGML_TYPE_Q6_K : t.type;
            }
        }
    }
    return t.type;
}

static void write_u32(FILE * f, uint32_t v) { if (fwrite(&v, 4, 1, f) != 1) throw std::runtime_error("write u32"); }
static void write_u64(FILE * f, uint64_t v) { if (fwrite(&v, 8, 1, f) != 1) throw std::runtime_error("write u64"); }
static void write_str(FILE * f, const std::string & s) {
    write_u64(f, s.size());
    if (!s.empty() && fwrite(s.data(), 1, s.size(), f) != s.size()) throw std::runtime_error("write str");
}

int main(int argc, char ** argv) {
    if (argc != 2) { fprintf(stderr, "usage: %s <in.gguf> > <out.gguf>\n", argv[0]); return 1; }
    FILE * fin = fopen(argv[1], "rb");
    if (!fin) { perror("open in"); return 1; }
    char magic[4];
    if (fread(magic, 1, 4, fin) != 4 || memcmp(magic, "GGUF", 4) != 0) throw std::runtime_error("bad magic");
    uint32_t ver = read_u32(fin);
    uint64_t n_tensors = read_u64(fin);
    uint64_t n_kv = read_u64(fin);
    if (ver != 3 || n_tensors != 911) throw std::runtime_error("expected GGUF v3");

    const uint64_t kv_start = (uint64_t) ftello(fin);
    uint64_t align = 32;
    for (uint64_t i = 0; i < n_kv; ++i) {
        std::string k = read_str(fin);
        uint32_t t = read_u32(fin);
        skip_val(fin, t, align, k == "general.alignment");
    }
    const uint64_t kv_end = (uint64_t) ftello(fin);
    std::vector<uint8_t> kv_raw(kv_end - kv_start);
    fseeko(fin, (off_t) kv_start, SEEK_SET);
    if (fread(kv_raw.data(), 1, kv_raw.size(), fin) != kv_raw.size()) throw std::runtime_error("read kv_raw");

    std::vector<TInfo> ts(n_tensors);
    uint64_t cur_new = 0, saved_bytes = 0, orig_conv = 0, new_conv = 0;
    int n_mtp = 0, n_bf16_q8 = 0, n_bf16_q6 = 0, n_q8_q6 = 0;
    for (uint64_t i = 0; i < n_tensors; ++i) {
        TInfo & t = ts[i];
        t.name = read_str(fin);
        t.nd = read_u32(fin);
        if (t.nd > 4) throw std::runtime_error("nd > 4");
        for (uint32_t d = 0; d < t.nd; ++d) t.ne[d] = read_u64(fin);
        t.type = read_u32(fin);
        t.old_off = read_u64(fin);
        t.new_type = target_type(t);
        t.old_bytes = tensor_bytes(t.type, t.numel());
        t.new_bytes = tensor_bytes(t.new_type, t.numel());
        t.new_off = cur_new;
        cur_new = align_up(cur_new + t.new_bytes, align);
        if (t.new_type != t.type) {
            if (t.new_type == GGML_TYPE_Q4_K) ++n_mtp;
            saved_bytes += t.old_bytes - t.new_bytes;
            orig_conv += t.old_bytes;
            new_conv += t.new_bytes;
            if (t.type == GGML_TYPE_BF16 && t.new_type == GGML_TYPE_Q8_0) ++n_bf16_q8;
            else if (t.type == GGML_TYPE_BF16 && t.new_type == GGML_TYPE_Q6_K) ++n_bf16_q6;
            else if (t.type == GGML_TYPE_Q8_0 && t.new_type == GGML_TYPE_Q6_K) ++n_q8_q6;
        }
    }
    const uint64_t hdr_end = (uint64_t) ftello(fin);
    const uint64_t old_data_start = align_up(hdr_end, align);

    fprintf(stderr, "Header: v%u tensors=%llu kv=%llu align=%llu\n", ver, (unsigned long long) n_tensors, (unsigned long long) n_kv, (unsigned long long) align);
    fprintf(stderr, "Convert: BF16->Q8_0=%d, BF16->Q6_K=%d, Q8_0->Q6_K=%d\n", n_bf16_q8, n_bf16_q6, n_q8_q6);
    fprintf(stderr, "Bytes: %.2f MB -> %.2f MB (SAVED %.2f MB)\n", orig_conv/1e6, new_conv/1e6, saved_bytes/1e6);
    fflush(stderr);

    if (n_mtp != 3 || n_bf16_q8 != 22 || n_bf16_q6 != 86 || n_q8_q6 != 281)
        throw std::runtime_error("unexpected tensor layout: use the pinned no-ple GGUF");
    FILE * fout = stdout;
    if (!fout) { perror("open out"); return 1; }
    if (fwrite(magic, 1, 4, fout) != 4) throw std::runtime_error("write magic");
    write_u32(fout, ver);
    write_u64(fout, n_tensors);
    write_u64(fout, n_kv);
    if (fwrite(kv_raw.data(), 1, kv_raw.size(), fout) != kv_raw.size()) throw std::runtime_error("write kv_raw");
    for (const auto & t : ts) {
        write_str(fout, t.name);
        write_u32(fout, t.nd);
        for (uint32_t d = 0; d < t.nd; ++d) write_u64(fout, t.ne[d]);
        write_u32(fout, t.new_type);
        write_u64(fout, t.new_off);
    }
    const uint64_t new_hdr_end = hdr_end; // directory types and offsets are fixed-width
    const uint64_t new_data_start = align_up(new_hdr_end, align);
    std::vector<uint8_t> zeros(std::max<uint64_t>(align, 1), 0);
    if (new_data_start > new_hdr_end) fwrite(zeros.data(), 1, new_data_start - new_hdr_end, fout);

    std::vector<uint8_t> cbuf(16 * 1024 * 1024);
    double worst_rel = 0.0, sum_cos = 0.0;
    int n_checked = 0;
    std::vector<uint8_t> src_b, dst_b;
    std::vector<float> frow, rrow;

    for (uint64_t i = 0; i < n_tensors; ++i) {
        const auto & t = ts[i];
        fseeko(fin, (off_t) (old_data_start + t.old_off), SEEK_SET);
        // Directory order is output order. Only the input requires seeking.
        if (t.new_type == t.type) {
            uint64_t rem = t.old_bytes;
            while (rem > 0) {
                size_t ch = (size_t) std::min<uint64_t>(rem, cbuf.size());
                if (fread(cbuf.data(), 1, ch, fin) != ch) throw std::runtime_error("read copy " + t.name);
                if (fwrite(cbuf.data(), 1, ch, fout) != ch) throw std::runtime_error("write copy " + t.name);
                rem -= ch;
            }
        } else {
            src_b.resize(t.old_bytes);
            dst_b.resize(t.new_bytes);
            if (fread(src_b.data(), 1, t.old_bytes, fin) != t.old_bytes) throw std::runtime_error("read conv " + t.name);
            const int64_t K = (int64_t) t.ne[0];
            const int64_t R = t.numel() / K;
            frow.resize((size_t) K * R);
            if (t.type == GGML_TYPE_BF16) {
                ggml_bf16_to_fp32_row((const ggml_bf16_t *) src_b.data(), frow.data(), (int64_t) K * R);
            } else if (t.type == GGML_TYPE_Q4_0) {
                const size_t rb = (size_t) (K / 32) * 18;
                for (int64_t r = 0; r < R; ++r) dequantize_row_q4_0(src_b.data() + (size_t) r * rb, frow.data() + (size_t) r * K, K);
            } else if (t.type == GGML_TYPE_Q8_0) {
                const size_t rb = (size_t) (K / 32) * 34;
                for (int64_t r = 0; r < R; ++r) dequantize_row_q8_0(src_b.data() + (size_t) r * rb, frow.data() + (size_t) r * K, K);
            } else {
                throw std::runtime_error("unsupported src type");
            }
            size_t got = ggml_quantize_chunk((enum ggml_type) t.new_type, frow.data(), dst_b.data(), 0, R, K, nullptr);
            if (got != t.new_bytes) throw std::runtime_error("quant byte mismatch " + t.name);
            if (fwrite(dst_b.data(), 1, t.new_bytes, fout) != t.new_bytes) throw std::runtime_error("write conv " + t.name);

            if (t.new_type == GGML_TYPE_Q4_K) {
                if (t.new_bytes % align) throw std::runtime_error("unexpected MTP padding");
                fprintf(stderr, "MTP %s Q4_0 -> Q4_K\n", t.name.c_str());
                continue; // these three tensors are already aligned
            }
            // Round-trip cosine similarity check on first row of every converted tensor.
            rrow.resize((size_t) K);
            if (t.new_type == GGML_TYPE_Q8_0) dequantize_row_q8_0(dst_b.data(), rrow.data(), K);
            else dequantize_row_q6_K(dst_b.data(), rrow.data(), K);
            double dot = 0, n1 = 0, n2 = 0, se = 0;
            for (int64_t k = 0; k < K; ++k) {
                double a = frow[k], b = rrow[k];
                dot += a * b; n1 += a * a; n2 += b * b; se += (a - b) * (a - b);
            }
            double cos_s = (n1 > 0 && n2 > 0) ? dot / (std::sqrt(n1) * std::sqrt(n2)) : 1.0;
            double rel = (n1 > 0) ? std::sqrt(se / n1) : 0.0;
            if (rel > worst_rel) worst_rel = rel;
            sum_cos += cos_s; ++n_checked;
            if (n_checked <= 5 || cos_s < 0.999) {
                fprintf(stderr, "  check %s (%u->%u): row0 cos=%.6f rel_rmse=%.5f\n", t.name.c_str(), t.type, t.new_type, cos_s, rel);
            }
        }
        uint64_t pad = align_up(t.new_bytes, align) - t.new_bytes;
        if (pad) fwrite(zeros.data(), 1, pad, fout);
    }
    fclose(fin);
    if (fclose(fout) != 0) throw std::runtime_error("close out");
    const uint64_t expected = new_data_start + cur_new;
    fprintf(stderr, "Output: %llu bytes\n", (unsigned long long) expected);
    return 0;
}
