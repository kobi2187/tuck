/* sys.audio's ALSA playback, the one C file every backend links
 * (alsa_shim.h says what each fn takes and gives). */
#include "alsa_shim.h"
#include "tuck_handles.h"
#include <alsa/asoundlib.h>
#include <string.h>
#pragma comment(lib, "asound")

static tuck_handles pcms = TUCK_HANDLES;
#define PCM(h) ((snd_pcm_t *)tuck_handle_at(&pcms, h))

/* A playback handle >= 0, or a negative ALSA error code. */
int64_t tk_pcm_open(const uint8_t *device, uint64_t size, int64_t rate, int64_t channels) {
  snd_pcm_t *pcm = NULL;
  char *name = malloc((size_t)size + 1);
  int rc;
  if (!name) abort();
  memcpy(name, device, (size_t)size);
  name[size] = 0;
  rc = snd_pcm_open(&pcm, name, SND_PCM_STREAM_PLAYBACK, 0);
  free(name);
  if (rc < 0) return rc;
  rc = snd_pcm_set_params(pcm, SND_PCM_FORMAT_S16_LE, SND_PCM_ACCESS_RW_INTERLEAVED,
                          (unsigned)channels, (unsigned)rate, 1, 100000);
  if (rc >= 0) return tuck_handle_add(&pcms, pcm);
  snd_pcm_close(pcm);
  return rc;
}

/* Frames accepted; negative on an unrecoverable error. */
int64_t tk_pcm_write(int64_t h, const uint8_t *data, uint64_t size, int64_t frameBytes) {
  snd_pcm_t *pcm = PCM(h);
  snd_pcm_uframes_t frames;
  snd_pcm_sframes_t n;
  if (!pcm || size == 0 || frameBytes <= 0) return 0;
  frames = (snd_pcm_uframes_t)(size / (uint64_t)frameBytes);
  n = snd_pcm_writei(pcm, data, frames);
  if (n >= 0) return n;
  n = snd_pcm_recover(pcm, (int)n, 1);
  return n < 0 ? n : snd_pcm_writei(pcm, data, frames);
}

void tk_pcm_drain(int64_t h) {
  snd_pcm_t *pcm = PCM(h);
  if (pcm) snd_pcm_drain(pcm);
}

void tk_pcm_close(int64_t h) {
  snd_pcm_t *pcm = tuck_handle_take(&pcms, h);
  if (pcm) snd_pcm_close(pcm);
}
