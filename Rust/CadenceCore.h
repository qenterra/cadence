#ifndef CADENCE_CORE_H
#define CADENCE_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Array pointers are borrowed for the duration of a call. Output arrays are
// caller allocated. For empty input, callers may pass null pointers.
typedef struct {
    uint64_t key;
    int64_t number;
    double duration;
    bool present;
} CadenceSortKey;
void cadence_sort(const CadenceSortKey *keys, size_t count, uint8_t field,
                  bool ascending, uint32_t *order);

typedef struct {
    uint64_t hash;
    uint64_t identity;
    bool has_probe;
    bool failed;
    bool known_hash;
    bool known_identity;
} CadenceDuplicateProbe;
void cadence_duplicates(const CadenceDuplicateProbe *probes, size_t count,
                        uint8_t *dispositions);

typedef struct {
    size_t start;
    size_t end;
} CadenceSidecarRange;
void cadence_sidecars(const uint64_t *audio_keys, size_t audio_count,
                      const uint64_t *lyric_keys, size_t lyric_count,
                      size_t *lyric_order, CadenceSidecarRange *matches);

void cadence_selection(const uint8_t *selected, size_t selected_count,
                       const uint8_t *visible, size_t visible_count, uint8_t *output);

typedef struct {
    size_t start;
    size_t length;
} CadenceRuleSpan;
typedef struct {
    CadenceRuleSpan artist;
    CadenceRuleSpan album;
    CadenceRuleSpan format;
    CadenceRuleSpan tags;
    int64_t year;
    bool favorite;
} CadenceRuleTrack;
typedef struct {
    uint8_t operation;
    uint8_t field;
    bool negated;
    CadenceRuleSpan span;
    int64_t lower;
    int64_t upper;
} CadenceRule;
void cadence_filter_rules(const CadenceRuleTrack *tracks, size_t track_count,
                          const CadenceRule *rules, size_t rule_count,
                          const uint8_t *text, size_t text_count,
                          const uint64_t *tags, size_t tag_count, uint8_t *output);

typedef struct {
    size_t offset;
    size_t length;
    double timestamp;
    uint8_t kind;
} CadenceLyricLine;
CadenceLyricLine *cadence_prepare_lrc(const uint8_t *bytes, size_t length, size_t *count);
void cadence_free_lrc(CadenceLyricLine *lines, size_t count);

uint8_t *cadence_flac_picture(const char *path, size_t *count, uint8_t *error);
void cadence_free_bytes(uint8_t *data, size_t count);
uint8_t cadence_rewrite_flac(const char *original, const char *temporary,
                             const char *title, const char *artist,
                             const char *album, int32_t year);

// Output holds up to five triples of normalized RGB channels.
size_t cadence_palette(const uint8_t *rgba, size_t count, double *rgb);
#endif
