/* sys.audio's ALSA playback: the C every backend calls (alsa.tuck declares
 * it). The `snd_pcm_t *` stays in alsa_shim.c; Tuck holds its handle (>= 0).
 * The device name and the frames cross as guarded `BufRead`s. */
#ifndef TK_ALSA_SHIM_H
#define TK_ALSA_SHIM_H
#include <stdint.h>

int64_t tk_pcm_open(const uint8_t *device, uint64_t size, int64_t rate, int64_t channels);
int64_t tk_pcm_write(int64_t h, const uint8_t *data, uint64_t size, int64_t frameBytes);
void tk_pcm_drain(int64_t h);
void tk_pcm_close(int64_t h);
#endif
