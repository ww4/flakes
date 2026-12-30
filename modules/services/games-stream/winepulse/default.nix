# Wine's PulseAudio driver with one bug fixed and one feature added (pulse.patch).
#
# The bug: when a sound stream runs dry, Wine fills in "silence" before the next
# samples, but as zeros. In 8-bit sound silence is 128 and zero is the loudest value
# there is, so JumpStart Kindergarten's speech, 8-bit clips played one after another,
# popped. Still so in Wine 11.0.
#
# The feature: better copies of a game's recorded sounds are played in place of the
# original ones, without touching the game. See hd.c.
#
# Builds only the driver's Unix half, not all of Wine.
wine:
wine.overrideAttrs (old: {
  name = "winepulse-${wine.version}";
  patches = (old.patches or [ ]) ++ [ ./pulse.patch ];
  postPatch = (old.postPatch or "") + ''
    cp ${./hd.c} dlls/winepulse.drv/hd.c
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
