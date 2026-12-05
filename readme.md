# Radio

A macOS receiver for broadcast radio, on desperado's decoders (Rust, linked
in through UniFFI): the counterpart of the `fmradio` and `dabradio` text
interfaces.

- Opens I/Q recordings (GQRX, RTL-SDR, Airspy and `iq_` names; `.zst`
  read as is), or an SDR plugged in (RTL-SDR by its serial number,
  Airspy).
- FM: stereo, RDS (name, text, PI, type, clock, alternative frequencies),
  level.
- DAB and DAB+: the ensemble's services to choose from, the one playing
  with its text (DLS) and slideshow; reception quality (FIC, audio).
- The band as a waterfall (a click picks a station or a DAB channel).
- Recordings: pause, back and forward, a position slider.
- Records the I/Q as received (GQRX-named, readable again), the audio as
  WAV or AAC (`.m4a`), into `~/Documents/data/radio/<year>/`.
- SDRs: gain (automatic, the RTL-SDR tuner's values, Airspy stages) and
  sample rate, changed while receiving.

HD Radio later.

## Building

```sh
scripts/build-ffi.sh   # desperado's libraries (needs ../desperado and Rust)
scripts/run.sh [recordings…]
```
