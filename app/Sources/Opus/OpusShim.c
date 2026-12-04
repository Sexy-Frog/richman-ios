#include "OpusShim.h"
#include "opus.h"
#include <stdlib.h>

struct TenkiOpus {
    OpusEncoder *encoder;
    OpusDecoder *decoder;
    int frame_samples;
};

TenkiOpus *tenki_opus_create(int sample_rate, int bitrate) {
    int error = OPUS_OK;
    TenkiOpus *codec = (TenkiOpus *)calloc(1, sizeof(TenkiOpus));
    if (!codec) return NULL;
    codec->encoder = opus_encoder_create(
        sample_rate, 1, OPUS_APPLICATION_VOIP, &error
    );
    if (error != OPUS_OK || !codec->encoder) {
        free(codec);
        return NULL;
    }
    opus_encoder_ctl(codec->encoder, OPUS_SET_BITRATE(bitrate));
    opus_encoder_ctl(codec->encoder, OPUS_SET_VBR(1));
    opus_encoder_ctl(codec->encoder, OPUS_SET_VBR_CONSTRAINT(0));
    opus_encoder_ctl(codec->encoder, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(codec->encoder, OPUS_SET_PACKET_LOSS_PERC(15));
    opus_encoder_ctl(codec->encoder, OPUS_SET_COMPLEXITY(7));
    opus_encoder_ctl(codec->encoder, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    opus_encoder_ctl(codec->encoder, OPUS_SET_DTX(0));
    opus_encoder_ctl(codec->encoder, OPUS_SET_LSB_DEPTH(16));

    codec->decoder = opus_decoder_create(sample_rate, 1, &error);
    if (error != OPUS_OK || !codec->decoder) {
        opus_encoder_destroy(codec->encoder);
        free(codec);
        return NULL;
    }
    codec->frame_samples = sample_rate / 50; /* 20 ms: lower latency and
                                              finer jitter adaptation */
    return codec;
}

void tenki_opus_destroy(TenkiOpus *codec) {
    if (!codec) return;
    if (codec->encoder) opus_encoder_destroy(codec->encoder);
    if (codec->decoder) opus_decoder_destroy(codec->decoder);
    free(codec);
}

int tenki_opus_frame_samples(TenkiOpus *codec) {
    return codec ? codec->frame_samples : 0;
}

int tenki_opus_encode(
    TenkiOpus *codec, const short *pcm, int samples,
    unsigned char *out, int max_bytes
) {
    if (!codec || !codec->encoder) return OPUS_BAD_ARG;
    return opus_encode(codec->encoder, pcm, samples, out, max_bytes);
}

int tenki_opus_decode(
    TenkiOpus *codec, const unsigned char *data, int len,
    short *pcm, int max_samples, int fec
) {
    if (!codec || !codec->decoder) return OPUS_BAD_ARG;
    return opus_decode(codec->decoder, data, len, pcm, max_samples, fec);
}
