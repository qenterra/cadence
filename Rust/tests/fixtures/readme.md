# Opus seek fixture

`seek-chirp.opus` is an original synthetic 2.375-second mono chirp, not a recording.
Its Opus header declares 312 initial padding frames at 48 kHz. The unit test
checks playback position before and after the demuxer switches to seeking.

To regenerate with FFmpeg (the tests themselves do not need FFmpeg):

```sh
ffmpeg -f lavfi -i 'aevalsrc=0.25*sin(2*PI*(123*t+100*t*t)):s=48000:d=2.375' \
  -fflags +bitexact -flags:a +bitexact -map_metadata -1 \
  -c:a libopus -b:a 12k -vbr off -serial_offset 1 seek-chirp.opus
```
