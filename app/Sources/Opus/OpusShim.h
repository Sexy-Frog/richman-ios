#ifndef TENKI_OPUS_SHIM_H
#define TENKI_OPUS_SHIM_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TenkiOpus TenkiOpus;

/// Creates a mono Opus encoder/decoder pair for voice.
TenkiOpus *tenki_opus_create(int sample_rate, int bitrate);
void tenki_opus_destroy(TenkiOpus *codec);
int tenki_opus_frame_samples(TenkiOpus *codec);

/// Returns the encoded byte count, or a negative Opus error.
int tenki_opus_encode(
    TenkiOpus *codec, const short *pcm, int samples,
    unsigned char *out, int max_bytes
);

/// Decodes one packet. Pass fec=1 with len=0 to synthesise concealment.
int tenki_opus_decode(
    TenkiOpus *codec, const unsigned char *data, int len,
    short *pcm, int max_samples, int fec
);

#ifdef __cplusplus
}
#endif

#endif
