{
  flake.nixosModules.audio = {
    pkgs,
    config,
    lib,
    ...
  }: let
    lsp = "${pkgs.lsp-plugins}/lib/ladspa/lsp-plugins-ladspa.so";
    deepfilter = "${pkgs.deepfilternet}/lib/ladspa/libdeep_filter_ladspa.so";

    # Built-in mic (Realtek ALC293 digital mic, route analog-input-internal-mic)
    # clipped at the codec: ACP merges "Capture" (-17.25..+30 dB, 0.75 dB steps)
    # and "Internal Mic Boost" (0..+30 dB) into one hardware volume, and 100 %
    # (also the saved route volume) meant +60 dB. Stock ACP mixer paths with the
    # two internal-mic paths patched: the boost is pinned to 0 dB ("zero") and
    # Capture is capped at step 47 (= +18 dB), so 100 % now means +18 dB. +15 dB
    # (step 43) was ~10 dB quieter than the IEM mic; +21 dB (step 51) clipped
    # loud speech (260 clipped samples), so +18 dB sits between the two.
    # WirePlumber hosts the ALSA monitor and reads ACP_PATHS_DIR (see below).
    # Only these internal-mic paths change; headset / USB mics are untouched.
    acpPaths = pkgs.runCommand "acp-paths-internal-mic" {} ''
      cp -r ${pkgs.pipewire}/share/alsa-card-profile/mixer/paths $out
      chmod -R u+w $out
      for f in $out/analog-input-internal-mic.conf $out/analog-input-internal-mic-always.conf; do
        awk '
          /^\[/ { sec = $0 }
          sec == "[Element Capture]" && $0 == "volume = merge" { print; print "volume-limit = 47"; next }
          (sec == "[Element Internal Mic Boost]" || sec == "[Element Int Mic Boost]") && $0 == "volume = merge" { print "volume = zero"; next }
          { print }
        ' "$f" > "$f.new"
        mv "$f.new" "$f"
        grep -q '^volume-limit = 47$' "$f"
        grep -q '^volume = zero$' "$f"
      done
    '';

    # priority.session of the virtual Clean Microphone / Enhanced Output: must
    # stay above every physical node (ALSA sources ~2000, the USB DAC sink is
    # bumped to 3000 below) so WirePlumber's default-node selection always picks
    # them while they exist. The defaults are purely declarative: see
    # node.restore-default-targets in wireplumber.extraConfig below.
    virtualNodePriority = 5000;

    # Builtin biquad node (mono; one per channel).
    bq = label: name: freq: q: gain: {
      type = "builtin";
      inherit name label;
      control = {
        Freq = freq;
        Q = q;
        Gain = gain;
      };
    };

    # Enhanced Output tone curve, built per channel (l/r). No limiter or
    # compressor follows, so the -6 dB pre-gain is the headroom: the largest
    # boost is +4.5 dB (sub-bass shelf) and the widener adds <= ~1.5 dB on side
    # content, so even a 0 dBFS master stays below full scale. Curve: deeper
    # sub-bass (shelf at 45 Hz), slight mud cut, a touch of presence and more
    # air (shelf at 12 kHz) for the "lower lows, higher highs" extension.
    # Calf Bass Enhancer (notch at 60 Hz) and Exciter (8-12 kHz comb) were
    # measured to colour the sound and are not used.
    eqNodes = side: [
      {
        type = "builtin";
        name = "pre_${side}";
        label = "linear";
        control = {
          Mult = 0.5; # -6 dB
          Add = 0.0;
        };
      }
      (bq "bq_lowshelf" "ls_${side}" 45.0 0.7 4.5)
      (bq "bq_peaking" "mud_${side}" 350.0 0.8 (-1.5))
      (bq "bq_peaking" "pres_${side}" 2500.0 0.9 1.0)
      (bq "bq_highshelf" "hs_${side}" 12000.0 0.6 3.0)
    ];
    eqLinks = side: [
      {
        output = "pre_${side}:Out";
        input = "ls_${side}:In";
      }
      {
        output = "ls_${side}:Out";
        input = "mud_${side}:In";
      }
      {
        output = "mud_${side}:Out";
        input = "pres_${side}:In";
      }
      {
        output = "pres_${side}:Out";
        input = "hs_${side}:In";
      }
    ];
    calfUri = name: "http://calf.sourceforge.net/plugins/${name}";
  in {
    options.my.audio.enable = lib.mkEnableOption "PipeWire audio, mic fix and noise filter chain";
    config = lib.mkIf config.my.audio.enable {
      # ==========================================================================
      # PipeWire core
      # ==========================================================================
      services.pipewire = {
        enable = true;
        alsa = {
          enable = true;
          support32Bit = true;
        };
        pulse.enable = true;
        wireplumber.enable = true;
        # Calf is LV2-only and pipewire's lv2 loader resolves plugins by URI via
        # LV2_PATH; this puts calf on the pipewire user service's LV2_PATH.
        extraLv2Packages = [pkgs.calf];

        extraConfig.pipewire = {
          "92-low-latency"."context.properties" = {
            "default.clock.rate" = 48000;
            # The USB DAC (CX31993) takes up to 384 kHz: the graph follows the
            # content rate (bit-transparent rate, no resampling) when nothing
            # else holds it at another rate. Processing is 32-bit float.
            "default.clock.allowed-rates" = [44100 48000 88200 96000 176400 192000 352800 384000];
            "default.clock.quantum" = 1024;
            "default.clock.min-quantum" = 32;
            "default.clock.max-quantum" = 2048;
          };
          # Highest-quality resampler (default 4) for the streams in the daemon,
          # i.e. both filter chains, whenever a rate conversion is unavoidable.
          "92-low-latency"."stream.properties"."resample.quality" = 10;

          # ======================================================================
          # Clean microphone: a system-level virtual source ("Clean Microphone").
          #
          #   mic -> highpass 90 Hz -> DeepFilterNet (noise, room, reverb tail)
          #       -> speech EQ -> de-esser -> compressor (even level)
          #       -> limiter (-1 dBFS)
          #
          # Runs inside pipewire itself, so it works in every app and before any
          # GUI starts. `nofail` keeps the sound server alive if the plugin or its
          # labels ever break - you only lose the clean mic, not all audio.
          # ======================================================================
          "93-clean-mic"."context.modules" = [
            {
              name = "libpipewire-module-filter-chain";
              flags = ["nofail"];
              args = {
                "node.description" = "Clean Microphone";
                "media.name" = "Clean Microphone";
                "filter.graph" = {
                  nodes = [
                    # -6 dB headroom trim: loud speech on the DAC mic reaches
                    # 0 dBFS and DeepFilterNet reported clipping (output > 1.0).
                    # The USB mic has no hardware volume in WirePlumber
                    # (route.hw-volume false), so this is done in software; the
                    # compressor below gives the 6 dB back.
                    {
                      type = "builtin";
                      name = "headroom";
                      label = "linear";
                      control = {
                        Mult = 0.5;
                        Add = 0.0;
                      };
                    }
                    {
                      type = "builtin";
                      name = "highpass";
                      label = "bq_highpass";
                      control = {
                        Freq = 90.0;
                        Q = 0.7;
                      };
                    }
                    {
                      type = "ladspa";
                      name = "denoise";
                      plugin = deepfilter;
                      label = "deep_filter_mono";
                      control = {
                        "Attenuation Limit (dB)" = 100.0; # no limit
                        "Post Filter Beta" = 0.02; # libDF default
                        # libDF runtime defaults (the LADSPA port defaults are
                        # -15/35/35): frames with local SNR < -10 dB get a zero
                        # mask, cleaner frames skip the costly DF stage.
                        "Min processing threshold (dB)" = -10.0;
                        "Max ERB processing threshold (dB)" = 30.0;
                        "Max DF processing threshold (dB)" = 20.0;
                        # Floor (in 10 ms frames) for the plugin's adaptive output
                        # buffer. The buffer starts at 1 frame and grows by one
                        # frame per underrun (each = 10 ms of zeros, heard as a
                        # robotic cut); below the quantum (1024 = 2.1 frames) the
                        # plugin blocks the shared realtime thread every cycle. With
                        # a floor of 2 it kept shrinking back and re-glitching (6
                        # cuts / 10 min live); 6 keeps whatever it grew to (1-2
                        # underruns at chain start, then none in 64 s tests).
                        "Min Processing Buffer (frames)" = 6;
                      };
                    }
                    # No VAD stage: the RNNoise VAD muted silence completely but
                    # added ~75 ms latency and cut 1-4 % of speech frames; for
                    # gaming, low latency and no cuts win (typing stays audible).
                    # Speech EQ: less mud, more presence, a touch of air, hiss cut.
                    {
                      type = "builtin";
                      name = "mud";
                      label = "bq_peaking";
                      control = {
                        Freq = 280.0;
                        Q = 1.0;
                        Gain = -2.5;
                      };
                    }
                    {
                      type = "builtin";
                      name = "presence";
                      label = "bq_peaking";
                      control = {
                        Freq = 3500.0;
                        Q = 0.9;
                        Gain = 2.5;
                      };
                    }
                    {
                      type = "builtin";
                      name = "air";
                      label = "bq_highshelf";
                      control = {
                        Freq = 10000.0;
                        Q = 0.7;
                        Gain = 1.5;
                      };
                    }
                    {
                      type = "builtin";
                      name = "hisscut";
                      label = "bq_lowpass";
                      control = {
                        Freq = 15500.0;
                        Q = 0.7;
                      };
                    }
                    # Light de-esser: the EQ boost above lifts sibilance.
                    {
                      type = "ladspa";
                      name = "deesser";
                      plugin = lsp;
                      label = "http://lsp-plug.in/plugins/ladspa/deesser_mono";
                      control = {
                        "Threshold (G)" = 0.178; # -15 dB
                        "Ratio" = 2.5;
                        "Attack time (ms)" = 2.0;
                        "Release time (ms)" = 40.0;
                      };
                    }
                    {
                      type = "ladspa";
                      name = "compressor";
                      plugin = lsp;
                      label = "http://lsp-plug.in/plugins/ladspa/compressor_mono";
                      control = {
                        # Downward only. The makeup brings speech to ~-23..-26
                        # dBFS RMS on both mics (measured on the user's
                        # recordings). It also lifts the DeepFilterNet residual,
                        # so it is kept moderate: silence ~-65 dBFS (IEM) and
                        # ~-52 dBFS (noisier built-in mic).
                        "Compression mode" = 0;
                        "Attack threshold (G)" = 0.0158; # -36 dBFS (= -30 before the -6 dB headroom trim)
                        "Ratio" = 3.5;
                        "Attack time (ms)" = 10.0;
                        "Release time (ms)" = 150.0;
                        "Knee (G)" = 0.501; # -6 dB
                        "Makeup gain (G)" = 5.012; # +14 dB (includes 6 dB back from the headroom trim)
                      };
                    }
                    {
                      type = "ladspa";
                      name = "limiter";
                      plugin = lsp;
                      label = "http://lsp-plug.in/plugins/ladspa/limiter_mono";
                      control = {
                        "Threshold (G)" = 0.891; # -1 dBFS
                        # Plugin defaults are 1; "Gain boost" would push the
                        # ceiling back to 0 dBFS.
                        "Automatic level regulation" = 0;
                        "Gain boost" = 0;
                      };
                    }
                  ];
                  links = [
                    {
                      output = "headroom:Out";
                      input = "highpass:In";
                    }
                    {
                      output = "highpass:Out";
                      input = "denoise:Audio In";
                    }
                    {
                      output = "denoise:Audio Out";
                      input = "mud:In";
                    }
                    {
                      output = "mud:Out";
                      input = "presence:In";
                    }
                    {
                      output = "presence:Out";
                      input = "air:In";
                    }
                    {
                      output = "air:Out";
                      input = "hisscut:In";
                    }
                    {
                      output = "hisscut:Out";
                      input = "deesser:Input";
                    }
                    {
                      output = "deesser:Output";
                      input = "compressor:Input";
                    }
                    {
                      output = "compressor:Output";
                      input = "limiter:Input";
                    }
                  ];
                  inputs = ["headroom:In"];
                  outputs = ["limiter:Output"];
                };
                "audio.rate" = 48000;
                "audio.channels" = 1;
                "audio.position" = ["MONO"];
                "capture.props" = {
                  "node.name" = "capture.clean_mic";
                  "node.passive" = true;
                };
                "playback.props" = {
                  "node.name" = "clean_mic";
                  "node.description" = "Clean Microphone";
                  "media.class" = "Audio/Source";
                  "priority.session" = virtualNodePriority;
                };
              };
            }
          ];

          # ======================================================================
          # Enhanced Output: a system-level virtual sink ("Enhanced Output") that
          # replaces JamesDSP. NLSound-like: open, uncompressed, extended lows and
          # highs, wide stage. No compressor or limiter: full dynamics ("music
          # breathes"); clipping is avoided by the -6 dB pre-gain instead.
          #
          #   -6 dB pre-gain -> tone EQ (pure biquads) -> Calf Stereo Tools (width)
          #
          # The playback side has NO target.object: WirePlumber links it to the
          # best physical sink (USB DAC when plugged in, speakers otherwise) and
          # re-links on hot-plug. Calf plugins are LV2 (found via LV2_PATH, set
          # through services.pipewire.extraLv2Packages). `nofail` keeps pipewire alive if anything breaks.
          # ======================================================================
          "94-enhanced-output"."context.modules" = [
            {
              name = "libpipewire-module-filter-chain";
              flags = ["nofail"];
              args = {
                "node.description" = "Enhanced Output";
                "media.name" = "Enhanced Output";
                "filter.graph" = {
                  nodes =
                    eqNodes "l"
                    ++ eqNodes "r"
                    ++ [
                      {
                        type = "lv2";
                        name = "width";
                        plugin = calfUri "StereoTools";
                        control = {
                          stereo_base = 0.18; # wider stage; 0.1 measured +1.8 dB side/mid, L=R content stays exactly mono
                        };
                      }
                    ];
                  links =
                    eqLinks "l"
                    ++ eqLinks "r"
                    ++ [
                      {
                        output = "hs_l:Out";
                        input = "width:in_l";
                      }
                      {
                        output = "hs_r:Out";
                        input = "width:in_r";
                      }
                    ];
                  inputs = ["pre_l:In" "pre_r:In"];
                  outputs = ["width:out_l" "width:out_r"];
                };
                # No audio.rate: the chain runs at the graph rate, so hi-res
                # content can reach the DAC without a detour through 48 kHz.
                "audio.channels" = 2;
                "audio.position" = ["FL" "FR"];
                "capture.props" = {
                  "node.name" = "enhanced_output";
                  "node.description" = "Enhanced Output";
                  "media.class" = "Audio/Sink";
                  "priority.session" = virtualNodePriority;
                  "audio.position" = ["FL" "FR"];
                };
                "playback.props" = {
                  "node.name" = "playback.enhanced_output";
                  "node.passive" = true;
                  "audio.position" = ["FL" "FR"];
                };
              };
            }
          ];
        };

        wireplumber.extraConfig = {
          # Defaults come from priority.session only. WirePlumber 0.5 otherwise
          # restores the last *configured* default (~/.local/state/wireplumber/
          # default-nodes) and gives it +30000 priority, which would beat the
          # virtual nodes forever once any app/GUI picked a physical device.
          # node.restore-default-targets is the setting that gates that state
          # (default-nodes/state-default-nodes.lua). node.stream.restore-target
          # likewise stops per-app remembered targets (e.g. a stale
          # sink that no longer exists) from overriding the default.
          "50-declarative-defaults"."wireplumber.settings" = {
            "node.restore-default-targets" = false;
            "node.stream.restore-target" = false;
          };

          # USB-C DAC (IEMs): prefer it over built-in/HDMI the moment it is
          # plugged in, and fall back to them automatically when unplugged.
          "52-usb-dac-priority"."monitor.alsa.rules" = [
            {
              matches = [{"node.name" = "~alsa_output.usb-.*";}];
              actions.update-props."priority.session" = 3000;
            }
          ];

          # Never suspend idle ALSA *inputs*: avoids the pop/dropout when a call
          # or recording starts and keeps the clean-mic chain warm. Outputs are
          # left to suspend when idle so the DAC/codec can power down on battery.
          "51-no-suspend"."monitor.alsa.rules" = [
            {
              matches = [{"node.name" = "~alsa_input.*";}];
              actions.update-props."session.suspend-timeout-seconds" = 0;
            }
          ];
        };
      };
      # Patched ACP mixer paths (built-in mic gain, see acpPaths above).
      systemd.user.services.wireplumber.environment.ACP_PATHS_DIR = "${acpPaths}";
      security.rtkit.enable = true;
      # ==========================================================================
      # Tools
      # ==========================================================================
      environment.systemPackages = with pkgs; [
        pwvucontrol
        pavucontrol
        pulsemixer
        pulseaudio # pactl CLI (server is PipeWire)
        lsp-plugins
        calf
        deepfilternet
        ladspa-sdk # analyseplugin, for inspecting plugin labels/ports
      ];
      services.speechd.enable = false;
    };
  };
}
