/* HanTool 받아쓰기용 TinyASR 한국어 명령줄 도우미. whisper-cli와 같이 녹음 한 건마다 실행하고 종료한다.
 * 사용법: tinyasr-cli -m <ko.tzf.gz> -v <silero_vad.onnx.gz> -f <16kHz mono 16-bit WAV> [-l ko] [-t N]
 * 표준 출력에는 인식한 글자만 쓴다. 네트워크를 쓰지 않는다.
 * 실시간 미리보기: tinyasr-cli --stream -m <모델> -v <vad> [-l ko] [-t N]
 *   표준 입력의 16kHz mono s16le PCM을 도착하는 대로 tinyasr streaming API에 넣고, 사건이 있을 때마다
 *   라이브러리의 JSON 배열을 한 줄씩 쓴다. 입력이 끝나면(EOF) 남은 사건을 쓰고 종료한다. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <zlib.h>
#include "tinyasr.h"

#define MODEL_LIMIT (256u << 20)
#define WAV_LIMIT (64u << 20)

/* gzip 파일 전체를 메모리로 푼다. 상한을 넘거나 손상됐으면 NULL. */
static uint8_t *read_gz(const char *path, size_t *len) {
    gzFile f = gzopen(path, "rb");
    if (!f) return NULL;
    size_t cap = 8u << 20, n = 0;
    uint8_t *buf = malloc(cap);
    while (buf) {
        if (n == cap) {
            if (cap >= MODEL_LIMIT) break;
            cap *= 2;
            uint8_t *bigger = realloc(buf, cap);
            if (!bigger) break;
            buf = bigger;
        }
        int r = gzread(f, buf + n, (unsigned)(cap - n));
        if (r < 0) break;
        if (r == 0) {
            if (gzclose(f) != Z_OK) { free(buf); return NULL; }
            *len = n;
            return buf;
        }
        n += (size_t)r;
    }
    gzclose(f);
    free(buf);
    return NULL;
}

static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint32_t le16(const uint8_t *p) { return p[0] | p[1] << 8; }

/* RIFF 조각을 순서대로 읽어 16kHz mono 16-bit PCM만 받는다(AVAudioRecorder의 여분 조각은 건너뛴다). */
static float *read_wav(const char *path, size_t *count) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    uint8_t *b = malloc(WAV_LIMIT);
    size_t n = b ? fread(b, 1, WAV_LIMIT, f) : 0;
    fclose(f);
    float *pcm = NULL;
    int format_ok = 0;
    if (n >= 12 && !memcmp(b, "RIFF", 4) && !memcmp(b + 8, "WAVE", 4)) {
        for (size_t at = 12; at + 8 <= n;) {
            size_t size = le32(b + at + 4), body = at + 8;
            if (size > n - body) size = n - body;
            if (!memcmp(b + at, "fmt ", 4) && size >= 16) {
                format_ok = (le16(b + body) == 1 || le16(b + body) == 0xfffe) && le16(b + body + 2) == 1
                    && le32(b + body + 4) == 16000 && le16(b + body + 14) == 16;
            } else if (!memcmp(b + at, "data", 4)) {
                if (!format_ok) break;
                *count = size / 2;
                pcm = malloc((*count ? *count : 1) * sizeof *pcm);
                for (size_t i = 0; pcm && i < *count; i++)
                    pcm[i] = (float)(int16_t)le16(b + body + 2 * i) / 32768.0f;
                break;
            }
            at = body + size + (size & 1);
        }
    }
    free(b);
    return pcm;
}

/* tinyasr_file_next의 JSON 배열([{"text":..,"start":..,"end":..,"join":true}])에서 단어만 출력한다. */
static void print_words(const char *p, int *any) {
    while ((p = strstr(p, "{\"text\":\""))) {
        p += 9;
        const char *end = p;
        while (*end && *end != '"') end += (*end == '\\' && end[1]) ? 2 : 1;
        const char *close = strchr(end, '}');
        const char *join = strstr(end, "\"join\":true");
        if (*any && !(join && close && join < close)) putchar(' ');
        for (const char *c = p; c < end; c++) {
            if (*c != '\\') { putchar(*c); continue; }
            c++;
            if (*c == 'n' || *c == 't' || *c == 'r') putchar(' ');
            else if (*c == 'u' && end - c > 4) c += 4; /* 제어 문자 이스케이프는 버린다 */
            else putchar(*c);
        }
        *any = 1;
        p = end;
    }
}

static int fail(const char *message) {
    fprintf(stderr, "tinyasr-cli: %s\n", message);
    return 1;
}

/* 사건 배열이 비어 있지 않으면 한 줄로 쓴다. 읽는 쪽이 사라졌으면 0. */
static int emit(const char *events) {
    if (!events || !strcmp(events, "[]")) return 1;
    return puts(events) >= 0 && fflush(stdout) == 0;
}

static int stream(tinyasr_models *m, const char *lang) {
    char err[512] = "";
    tinyasr_session *s = tinyasr_session_new(m, lang, NULL, 0, 0, err, sizeof err);
    if (!s) return fail(err);
    uint8_t bytes[6400 + 1]; /* 최대 0.2초 + 앞 읽기에서 남은 홀수 바이트 */
    float pcm[3200 + 1];
    size_t carry = 0;
    int ok = 1;
    while (ok) {
        ssize_t got = read(STDIN_FILENO, bytes + carry, 6400);
        if (got <= 0) break;
        size_t total = carry + (size_t)got, n = total / 2;
        for (size_t i = 0; i < n; i++) pcm[i] = (float)(int16_t)le16(bytes + 2 * i) / 32768.0f;
        carry = total & 1;
        if (carry) bytes[0] = bytes[total - 1];
        if (n) ok = emit(tinyasr_session_push(s, pcm, n));
    }
    if (ok) ok = emit(tinyasr_session_finish(s));
    tinyasr_session_free(s);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    const char *model = NULL, *vad = NULL, *wav = NULL, *lang = "ko";
    int threads = 4, live = argc > 1 && !strcmp(argv[1], "--stream");
    for (int i = live ? 2 : 1; i + 1 < argc; i += 2) {
        if (!strcmp(argv[i], "-m")) model = argv[i + 1];
        else if (!strcmp(argv[i], "-v")) vad = argv[i + 1];
        else if (!strcmp(argv[i], "-f")) wav = argv[i + 1];
        else if (!strcmp(argv[i], "-l")) lang = argv[i + 1];
        else if (!strcmp(argv[i], "-t")) threads = atoi(argv[i + 1]);
        else return fail("unknown option");
    }
    if (!model || !vad || (!live && !wav)) return fail("usage: -m model.tzf.gz -v vad.onnx.gz -f audio.wav [-l ko] [-t N]");

    /* 성능 코어 수보다 많은 스레드는 느린 코어를 기다리게 한다. */
    int fast = 0;
    size_t fast_size = sizeof fast;
    if (sysctlbyname("hw.perflevel0.physicalcpu", &fast, &fast_size, NULL, 0) == 0 && fast > 0 && threads > fast)
        threads = fast;

    size_t samples = 0, asr_len = 0, vad_len = 0;
    float *pcm = live ? NULL : read_wav(wav, &samples);
    if (!live && !pcm) return fail("cannot read 16 kHz mono 16-bit WAV");
    uint8_t *asr = read_gz(model, &asr_len), *vad_data = read_gz(vad, &vad_len);
    if (!asr || !vad_data) return fail("cannot read model files");

    char err[512] = "";
    tinyasr_models *m = tinyasr_load(asr, asr_len, vad_data, vad_len, err, sizeof err);
    free(asr);
    free(vad_data);
    if (!m) return fail(err);
    tinyasr_set_threads(m, threads > 1 ? (uint32_t)threads : 1);
    if (live) {
        int status = stream(m, lang);
        tinyasr_free(m);
        return status;
    }
    tinyasr_file *file = tinyasr_file_new(m, lang, 0, err, sizeof err);
    if (!file) return fail(err);

    int any = 0;
    const char *piece;
    for (size_t at = 0; at < samples; at += 16000) {
        tinyasr_file_push(file, pcm + at, samples - at < 16000 ? samples - at : 16000);
        while ((piece = tinyasr_file_next(file))) print_words(piece, &any);
    }
    tinyasr_file_finish(file);
    while ((piece = tinyasr_file_next(file))) print_words(piece, &any);
    putchar('\n');

    tinyasr_file_free(file);
    tinyasr_free(m);
    free(pcm);
    return fflush(stdout) == 0 ? 0 : 1;
}
