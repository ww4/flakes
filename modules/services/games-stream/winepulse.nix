# Wine's PulseAudio driver with one bug fixed. When a sound stream runs dry,
# Wine fills in "silence" before the next samples, but as zeros. In 8-bit sound
# silence is 128 and zero is the loudest value there is, so JumpStart
# Kindergarten's speech, 8-bit clips played one after another, popped.
# Still so in Wine 11.0. Builds only the driver's Unix half, not all of Wine.
wine:
wine.overrideAttrs (old: {
  name = "winepulse-${wine.version}";
  postPatch = (old.postPatch or "") + ''
    substituteInPlace dlls/winepulse.drv/pulse.c --replace-fail \
      'buf = calloc(1, to_write);' \
      'buf = malloc(to_write); silence_buffer(stream->ss.format, buf, to_write);'
  '';
  buildPhase = ''
    make -j$NIX_BUILD_CORES dlls/winepulse.drv/winepulse.so
  '';
  installPhase = ''
    install -D dlls/winepulse.drv/winepulse.so $out/winepulse.so
  '';
  postInstall = "";
  postFixup = "";
  doCheck = false;
})
