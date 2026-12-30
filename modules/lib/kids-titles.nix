# The kids' old learning programs: what each one needs to run. Shared by
# modules/kids-programs.nix (installed, on shaun) and
# modules/services/games-stream.nix (in a browser, from gromit).
#
# exe, args: the Windows command. dir: the folder to start it in, under the
# prefix's drive_c. cdDir: start it in this folder of its disc (R:) instead.
# midi = true: the program plays music as MIDI notes, so run a synthesizer
# alongside it to turn them into sound.
# rev: raise it when the archived `prefix` changes. Everyone then starts from
# the new one; saved games from the old one stay in its folder, unused.
# patched: programs under drive_c to refresh from the archive at every start.
# game: the program that exe starts as the game itself, if that one does not get
# the keyboard without help; see kids-focus.nix.
# window = true: run inside a 640x480 Wine desktop window, for programs that
# draw in the corner of a modern screen instead of centering themselves.
{ pkgs }:

{
  jumpstart-kindergarten = {
    name = "JumpStart Kindergarten";
    exe = ''C:\KA\KG\KG.EXE'';
    dir = "KA/KG";
    midi = true;
  };
  jumpstart-1st-grade = {
    name = "JumpStart 1st Grade";
    exe = ''C:\KA\FG\FG.EXE'';
    dir = "KA/FG";
    midi = true;
  };
  jumpstart-kindergarten-reading = {
    name = "JumpStart Kindergarten Reading";
    exe = ''C:\KA\JSKR\JSKR.EXE'';
    dir = "KA/JSKR";
    midi = true; # without any MIDI device it hangs on its splash screen
    window = true;
    game = "aces.exe";
    # After a pause it filled the missed time with silence far past the end of its
    # sound buffer, and crashed when somebody came back to it.
    patched = [ "KA/JSKR/ACES.EXE" ];
  };
  jumpstart-artist = {
    name = "JumpStart Artist";
    exe = ''C:\Program Files (x86)\Knowledge Adventure\JSARTIST\jsartist.exe'';
    dir = "Program Files (x86)/Knowledge Adventure/JSARTIST";
    window = true;
  };
  # The archived Blaster discs carry a small replacement for their SmartHeap
  # memory library, which crashes under Wine. They look for their help files (the
  # red book in Math Blaster) in the folder they were started from.
  mathblaster = {
    name = "Math Blaster Ages 4-6";
    exe = ''R:\mbjr32.exe'';
    args = [ ''R:\mbjr.bap'' ];
    cdDir = ".";
  };
  readingblaster = {
    name = "Reading Blaster Ages 4-6";
    exe = ''R:\win95\rbjr32.exe'';
    args = [ ''R:\win95\rbjr.bap'' ];
    cdDir = "WIN95";
  };
  # Says "Please set your monitor to 256 colors" first. Press OK; it runs fine.
  # This is the disc's Windows 95 version, patched to see 128 MB of memory: it
  # overflows on a modern PC. The Windows 3.1 one runs out of memory (rev 1).
  richard-scarry = {
    name = "Richard Scarry's Best Reading Program";
    exe = ''C:\Program Files\Richard Scarry\Best Reading Program\rsread95.exe'';
    dir = "Program Files/Richard Scarry/Best Reading Program";
    rev = 2;
  };
  # A 16-bit Windows program. Wine 11.0's combined 32/64-bit build mixes up
  # its memory segments, so it could not read its maps (rev 1). Fixed upstream
  # in e1a2843c, 2026-12-14; until a release has that, use the 32-bit Wine.
  world-discovery = {
    name = "World Discovery Deluxe";
    exe = ''C:\wd\WD_DEL.EXE'';
    dir = "wd";
    wine = pkgs.wine;
    rev = 2;
  };
  # Its ACES.EXE is patched to run on more than 256 colors and to redraw the
  # whole screen when the colors change.
  jumpstart-toddlers = {
    name = "JumpStart Toddlers";
    exe = ''C:\KA\TODDLER\TODDLER.EXE'';
    dir = "KA/TODDLER";
    midi = true;
    window = true;
  };
  # The burned disc was named "Music_Ace"; the program wants "Music Ace", so
  # that is the name in the archived copy's .windows-label.
  music-ace = {
    name = "Music Ace";
    exe = ''C:\Program Files (x86)\Harmonic Vision\Music Ace\MusicAce.exe'';
    dir = "Program Files (x86)/Harmonic Vision/Music Ace";
    midi = true;
    # Without its own window it hangs on its logo when the PC is slow to start
    # it, such as the first time after a reboot.
    window = true;
  };
  # Seven PDF workbooks; just opens the folder.
  getty-dubay = { name = "Getty-Dubay Handwriting Books"; folder = true; };
}
