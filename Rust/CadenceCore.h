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
void cadence_sort_titles(const CadenceRuleSpan *keys, size_t count,
                         const uint8_t *text, size_t text_count, bool ascending,
                         uint32_t *order);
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
    size_t album;
    size_t artist;
    size_t direct_start;
    size_t direct_count;
    size_t effective_start;
    size_t effective_count;
} CadenceTagTrack;
typedef struct {
    size_t album_tracks;
    size_t artist_tracks;
    size_t artist_albums;
    size_t paired_tracks;
    size_t seed;
} CadenceTagEvidence;
void cadence_track_tag_evidence(const CadenceTagTrack *tracks, size_t track_count,
                                size_t target_index, const size_t *tags,
                                size_t tag_count, CadenceTagEvidence *output,
                                size_t output_count);

typedef struct {
    size_t artist;
    size_t direct_start;
    size_t direct_count;
} CadenceTagAlbum;
void cadence_album_tag_evidence(const CadenceTagTrack *tracks, size_t track_count,
                                const CadenceTagAlbum *albums, size_t album_count,
                                size_t target_index, const size_t *tags,
                                size_t tag_count, CadenceTagEvidence *output,
                                size_t output_count);

typedef struct {
    size_t start;
    size_t length;
    uint64_t byte_count;
} CadenceRelocationFile;
size_t cadence_verify_relocation_sizes(const char *root, const uint8_t *paths,
                                       size_t path_length, const CadenceRelocationFile *files,
                                       size_t file_count);

typedef struct {
    intptr_t previous;
    bool insert;
} CadenceTrackChange;
typedef struct {
    size_t source;
    size_t destination;
} CadenceTrackMove;
// IDs are packed into 16 bytes each. Row edits use old indices for removal
// and final indices for insertion. A single native move is returned separately.
uint8_t cadence_track_diff(const uint8_t *old, size_t old_count,
                           const uint8_t *current, size_t current_count,
                           size_t edit_budget, uint8_t *removed,
                           CadenceTrackChange *changes, CadenceTrackMove *moved);

typedef struct {
    double origin_x;
    double origin_y;
    double offset_x;
    double offset_y;
    double velocity_x;
    double velocity_y;
    double gravity;
    double drag;
    double size;
    double spin;
    double started_at;
    double lifetime;
    double peak_opacity;
    double travel_opacity;
} CadenceParticle;
typedef struct {
    double x;
    double y;
    double size;
    double opacity;
    double shard;
    double rotation;
} CadenceParticleFrame;
bool cadence_particle_sample(const CadenceParticle *particle, double time,
                              CadenceParticleFrame *sample);
void cadence_particle_keyframes(const CadenceParticle *particles, size_t count,
                                 const double *times, size_t frame_count,
                                 CadenceParticleFrame *frames);

typedef struct CadenceBassFilter CadenceBassFilter;
CadenceBassFilter *cadence_bass_create(double rate, size_t channels);
size_t cadence_bass_levels(CadenceBassFilter *state, const void *channel_buffers,
                           size_t frames, size_t frames_per_level, float *levels,
                           size_t capacity);
void cadence_bass_free(CadenceBassFilter *state);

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

typedef struct {
    uint8_t *json;
    size_t json_count;
    uint8_t *artwork;
    size_t artwork_count;
} CadenceAudioProbe;

typedef bool (*CadenceAudioCancel)(void);
bool cadence_probe_audio(const char *source, bool properties, bool cover, CadenceAudioProbe *output);
bool cadence_render_caf(const char *source, const char *target, CadenceAudioCancel cancel);
typedef struct CadencePCMStream CadencePCMStream;
CadencePCMStream *cadence_pcm_stream_open(const char *source, double start_seconds);
int32_t cadence_pcm_stream_read_planar(CadencePCMStream *stream, const void *output,
                                        size_t capacity, uint32_t rate, size_t channels);
void cadence_pcm_stream_cancel(CadencePCMStream *stream);
void cadence_pcm_stream_close(CadencePCMStream *stream);


typedef struct CadenceAudioAnalysis CadenceAudioAnalysis;
CadenceAudioAnalysis *cadence_analysis_create(uint32_t rate, size_t channels, uint64_t frames, bool fingerprint_only);
void cadence_analysis_add(CadenceAudioAnalysis *state, const void *buffers, size_t frames);
uint8_t *cadence_analysis_finish(CadenceAudioAnalysis *state, size_t *count);
void cadence_analysis_free(CadenceAudioAnalysis *state);
uint8_t *cadence_analysis_file(const char *path, double duration, bool fingerprint_only,
                              size_t *count, CadenceAudioCancel cancel);
bool cadence_fingerprints_match(const uint32_t *first, size_t first_count,
                                const uint32_t *second, size_t second_count);
size_t cadence_analysis_bass_count(const CadenceAudioAnalysis *state);
double cadence_analysis_copy_bass(const CadenceAudioAnalysis *state, float *output, size_t count);
#endif
