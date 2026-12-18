{
  lib,
  stdenv,
  stdenvNoCC,
  swift,
  swiftpm,
  ffmpeg,
  gifski,
}: let
  inherit (lib) platforms;
  # Only the file-transcription helper needs Xcode 26+. Keep the GUI, ffmpeg
  # and regular checks on the repository's normal Nix Swift toolchain.
  speechFile = stdenvNoCC.mkDerivation {
    name = "video-encode-transcribe-file";
    dontUnpack = true;
    __noChroot = true;
    dontFixup = true;
    buildPhase = ''
      mkdir -p "$TMPDIR/home"
      env -i HOME="$TMPDIR/home" TMPDIR="$TMPDIR" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        /usr/bin/xcrun --sdk macosx swiftc -parse-as-library -O \
        -target ${stdenv.hostPlatform.darwinArch}-apple-macos26.0 \
        ${./SpeechCue.swift} ${./SpeechFile.swift} -o transcribe-file
    '';
    installPhase = ''
      install -Dm755 transcribe-file "$out/bin/transcribe-file"
    '';
  };
in
  stdenv.mkDerivation {
    pname = "video-encode";
    version = "1.0.0";
    src = ./.;
    nativeBuildInputs = [swift swiftpm];
    nativeCheckInputs = [ffmpeg gifski];
    # Swift defaults to the build host's OS version, not the SDK deployment target.
    swiftTarget = "${stdenv.hostPlatform.darwinArch}-apple-macosx${stdenv.hostPlatform.darwinMinVersion}";
    # cc-wrapper compares the native versioned macosx triple literally with apple-darwin.
    NIX_CC_WRAPPER_SUPPRESS_TARGET_WARNING = 1;
    doCheck = true;
    checkPhase = ''
      runHook preCheck
      bash test.sh -target "$swiftTarget"
      runHook postCheck
    '';
    buildPhase = ''
      runHook preBuild
      swiftc -target "$swiftTarget" -swift-version 5 -O WordBoundaries.swift SpeechCue.swift Captions.swift LocalSpeech.swift AudioCard.swift AudioPreview.swift AudioEditor.swift HLS.swift VODResolver.swift ClipTimeline.swift ClipSettings.swift ClipPreview.swift ClipEditor.swift Engine.swift ProfileStore.swift EncodeModel.swift main.swift -o video-encode
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      app="$out/Applications/Video Encode.app/Contents"
      mkdir -p "$app/MacOS" "$app/Resources" "$out/bin"
      cp video-encode "$app/MacOS/video-encode"
      substitute Info.plist "$app/Info.plist" \
        --replace-fail '@minimumSystemVersion@' '${stdenv.hostPlatform.darwinMinVersion}'
      ln -s ${speechFile}/bin/transcribe-file "$app/Resources/transcribe-file"
      cp profiles.json "$app/Resources/profiles.json"
      ln -s ${ffmpeg}/bin/ffmpeg "$app/Resources/ffmpeg"
      ln -s ${ffmpeg}/bin/ffprobe "$app/Resources/ffprobe"
      ln -s ${gifski}/bin/gifski "$app/Resources/gifski"
      ln -s "$app/MacOS/video-encode" "$out/bin/video-encode"
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      "$out/bin/video-encode" --validate-profiles profiles.json
      for executable in "$out/bin/video-encode" "$out/Applications/Video Encode.app/Contents/MacOS/video-encode"; do
        if "$executable" --encode unknown-profile "$TMPDIR" missing.mov > cli-error.log 2>&1; then
          echo 'Unknown profile unexpectedly succeeded' >&2
          exit 1
        fi
        grep -q 'Unknown profile: unknown-profile. Available:' cli-error.log
      done
      runHook postInstallCheck
    '';
    meta = {
      description = "Native macOS video encoding with a drag-and-drop queue";
      platforms = platforms.darwin;
      mainProgram = "video-encode";
    };
  }
