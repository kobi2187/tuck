/* C impl module for sys.audio's ALSA playback, the twin of alsa_shim.nim. */
#define _DEFAULT_SOURCE 1
#include "tuck_shim.h"
#include <alsa/asoundlib.h>
#pragma comment(lib, "asound")

TUCK_TABLE(snd_pcm_t *, pcms)
static snd_pcm_t *pcm_of(int64_t h) { return pcms_at(h) ? *pcms_at(h) : 0; }

/* A playback handle >= 0, or a negative ALSA error code. */
int64_t tuck_pcmOpen(tk_str device, int64_t rate, int64_t channels) {
  snd_pcm_t *pcm = 0;
  char *name = tuck_cstr(device);
  int rc = snd_pcm_open(&pcm, name, SND_PCM_STREAM_PLAYBACK, 0);
  free(name);
  if (rc < 0) return rc;
  rc = snd_pcm_set_params(pcm, SND_PCM_FORMAT_S16_LE, SND_PCM_ACCESS_RW_INTERLEAVED,
                          (unsigned)channels, (unsigned)rate, 1, 100000);
  if (rc >= 0) return pcms_add(pcm);
  snd_pcm_close(pcm);
  return rc;
}
/* Frames accepted; negative on an unrecoverable error. */
int64_t tuck_pcmWrite(int64_t h, tk_seq data, int64_t frameBytes) {
  snd_pcm_uframes_t frames;
  int64_t n;
  if (!pcm_of(h) || data.len == 0 || frameBytes <= 0) return 0;
  frames = (snd_pcm_uframes_t)(data.len / frameBytes);
  n = snd_pcm_writei(pcm_of(h), data.p, frames);
  if (n >= 0) return n;
  n = snd_pcm_recover(pcm_of(h), (int)n, 1);
  return n < 0 ? n : snd_pcm_writei(pcm_of(h), data.p, frames);
}
void tuck_pcmDrain(int64_t h) {
  if (pcm_of(h)) snd_pcm_drain(pcm_of(h));
}
void tuck_pcmClose(int64_t h) {
  if (!pcm_of(h)) return;
  snd_pcm_close(pcm_of(h));
  *pcms_at(h) = 0;
}
