# Radio

A macOS receiver for broadcast radio, on desperado's decoders (Rust, linked
in through UniFFI): the counterpart of the `fmradio` and `dabradio` text
interfaces.

![Radio playing TSF JAZZ over DAB+, with its slideshow and the song recognised by Shazam](docs/screenshot.png)

- Opens I/Q recordings (GQRX, RTL-SDR, Airspy and `iq_` names; `.zst`
  read as is), or an SDR plugged in (RTL-SDR by its serial number,
  Airspy).
- FM: stereo, RDS (name, text, PI, type, clock, alternative frequencies),
  level.
- China Digital Radio (CDR) and HD Radio: when an FM station carries one, its
  digital services to choose from next to the FM sound; for HD Radio, with
  their names and what they play.
- DAB and DAB+: the ensemble's services to choose from, the one playing
  with its text (DLS) and slideshow; reception quality (FIC, audio).
- Scans: the FM band (stations found on the spectrum, named by RDS) and the
  DAB channels (ensembles and their services), remembered; a station heard
  by chance is added. FM stations are named after their DAB service when
  both share an identifier (PI and SId): RADIO CLASSIQUE rather than the
  song titles its RDS carries.
- Shazam: the song playing, from the last 12 seconds heard.
- An SDR that fails (claimed by another program, unplugged) is opened
  again, after 1 s, 2 s, 4 s… up to 30 s.
- The band as a waterfall (a click picks a station or a DAB channel).
- Recordings: pause, back and forward, a position slider.
- Records the I/Q as received (GQRX-named, readable again), the audio as
  WAV or AAC (`.m4a`), into `~/Documents/data/radio/<year>/`.
- SDRs: gain (automatic, the RTL-SDR tuner's values, Airspy stages), sample
  rate and bias tee (power for an amplifier through the antenna cable; off
  by default), changed while receiving.

## Download

Each build on GitHub Actions leaves a universal `Radio.app` (Apple silicon
and Intel) as an artifact of its run, and each `v*` tag a release. The app
is not notarized yet: macOS offers to move it to the Bin. Remove the
quarantine macOS puts on downloads, then open it:

```sh
xattr -dr com.apple.quarantine Radio.app
```

(or choose "Done", then Open Anyway in System Settings → Privacy &
Security).

## Building

macOS 14 or later, Xcode (Swift 6) and Rust.

```sh
scripts/build-ffi.sh   # desperado's decoders, as a static library and its Swift API
scripts/fetch-sherpa.sh  # sherpa-onnx, for transcripts, as a static xcframework in Vendor/
scripts/run.sh [recordings…]
```

`build-ffi.sh` builds the desperado release named in `ffi/Cargo.toml`. A
desperado repository next to this one (`../desperado`), or one named by
`DESPERADO=path`, is used instead, to work on both together;
`DESPERADO=release` keeps the release.

## License

MIT (see `license.md`). The application includes desperado (MIT), UniFFI
(MPL-2.0) and the Fraunhofer FDK AAC library (its own license) for DAB+.
Transcripts use sherpa-onnx (Apache-2.0); their models (SenseVoice,
Parakeet, Silero VAD) are downloaded on first use, under their own licenses.
