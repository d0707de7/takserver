{
  description = "TAK Server build";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    takserver-src = {
      url = "github:TAK-Product-Center/Server/5187abd4";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, flake-utils, takserver-src }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };

        version = "5.7";
        release = "RELEASE-14";
        fullVersion = "${version}-${release}";

        jdk = pkgs.jdk17;
        gradle = pkgs.gradle.override { java = jdk; };
        nodejs22 = pkgs.nodejs_22;

        src = takserver-src;

        # Gradle init script that resolves all dependency configurations
        # by copying each resolved artifact to a file, forcing Gradle to
        # actually download the JARs into files-2.1 (not just resolve the
        # dependency graph in memory).
        resolveAllDepsInit = pkgs.writeText "resolve-all-deps.gradle" ''
          allprojects {
            tasks.register('resolveAllDeps') {
              doLast {
                configurations.each { config ->
                  if (config.canBeResolved) {
                    try {
                      config.resolvedConfiguration.resolvedArtifacts.each { art ->
                        logger.info("Resolved: {}", art.file)
                      }
                    } catch (e) {
                      logger.info("Could not resolve {}: {}", config.name, e.message)
                    }
                  }
                }
              }
            }
          }
        '';

        # Gradle init script that disables the node-gradle plugin download
        # and forces deterministic archive output. The download property
        # must be set after project evaluation because the build.gradle
        # node { download = true } block would otherwise override it.
        # npm install tasks are disabled because node_modules are
        # pre-populated from the deps FOD.
        offlineBuildInit = pkgs.writeText "offline-build.gradle" ''
          gradle.projectsEvaluated {
            rootProject.allprojects { proj ->
              proj.pluginManager.withPlugin('com.github.node-gradle.node') {
                proj.node {
                  download = false
                }
              }
              // Disable npm install tasks. The node_modules directories
              // are pre-populated from the deps FOD, so running npm
              // install would fail (no network) and is unnecessary.
              ['webappAngularNpmInstall', 'npmInstall', 'nodeSetup'].each { taskName ->
                try {
                  proj.tasks.named(taskName).configure {
                    enabled = false
                  }
                } catch (Exception e) {
                  // Task may not exist in all projects.
                }
              }
            }
          }
          gradle.projectsLoaded {
            rootProject.allprojects {
              tasks.withType(AbstractArchiveTask) {
                preserveFileTimestamps = false
                reproducibleFileOrder = true
              }
            }
          }
        '';

        # Phase 1: Fixed-output derivation that fetches all Gradle and npm
        # dependencies with network access. On Linux, the FOD mechanism
        # grants network access inside the sandbox. On macOS (no sandbox),
        # the FOD hash still pins reproducibility.
        #
        # The output is a flat tarball to ensure deterministic hashing:
        # only the actual downloaded Maven artifacts are preserved (they
        # are content-addressed), stripped of Gradle's non-deterministic
        # binary index files.
        deps = pkgs.stdenv.mkDerivation {
          name = "takserver-deps.tar.zst";
          inherit src;

          nativeBuildInputs = [
            jdk
            gradle
            nodejs22
            pkgs.git
            pkgs.cacert
            pkgs.zstd
          ];

          # Disable the nixpkgs Gradle setup hooks. The gradle()
          # shell function injected by the hook prepends --offline when
          # MITM_CACHE_CA is unset, which prevents dependency fetching.
          dontUseGradleConfigure = true;
          dontUseGradleBuild = true;
          dontUseGradleCheck = true;

          outputHashAlgo = "sha256";
          outputHashMode = "flat";
          # To update: set to pkgs.lib.fakeHash, run 'nix build .#deps',
          # then paste the 'got:' hash from the error message here.
          outputHash = "sha256-MGa9xBRrPr/LKtfXPDZe+bp6Ce71oySw0h+sGsdZ0Ek=";

          buildPhase = ''
            export HOME=$TMPDIR
            export GRADLE_USER_HOME=$TMPDIR/gradle-home
            export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt

            # Source is read-only; copy to writable location.
            cp -r . $TMPDIR/src-work
            chmod -R u+w $TMPDIR/src-work
            cd $TMPDIR/src-work

            # Fake git repo for grgit version detection.
            git init .
            git config user.email "nix@localhost"
            git config user.name "nix"
            git add -A
            git commit -m "build" --allow-empty
            git tag "${fullVersion}"

            cd src

            # Resolve every Gradle dependency configuration.
            gradle --no-daemon --info \
              --init-script ${resolveAllDepsInit} \
              resolveAllDeps || true

            # Trigger protobuf plugin to download protoc and grpc-java.
            gradle --no-daemon --info \
              :takserver-protobuf:generateProto || true

            # Trigger node-gradle plugin to cache its Node.js tarballs.
            gradle --no-daemon --info \
              :takserver-core:nodeSetup \
              :federation-hub-ui:nodeSetup \
              :takserver-tool-ui:nodeSetup || true

            # Install npm dependencies using lockfiles. The upstream
            # source does not include package-lock.json, so we inject
            # them from the local npm-lockfiles/ directory.
            cp ${./npm-lockfiles/takserver-core/package-lock.json} \
              takserver-core/src/main/webapp-angular/package-lock.json
            cp ${./npm-lockfiles/federation-hub-ui/package-lock.json} \
              federation-hub-ui/src/main/webapp-angular/package-lock.json
            cp ${./npm-lockfiles/takserver-tool-ui/package-lock.json} \
              takserver-tool-ui/package-lock.json
            (cd takserver-core/src/main/webapp-angular && npm ci --legacy-peer-deps)
            (cd federation-hub-ui/src/main/webapp-angular && npm ci --legacy-peer-deps)
            (cd takserver-tool-ui && npm ci)
          '';

          installPhase = ''
            cd $TMPDIR
            mkdir -p deps/m2

            # Extract downloaded Maven artifacts from the Gradle cache and
            # reorganize into a standard Maven local repository layout.
            # Gradle stores them as: group/artifact/version/sha1hash/file
            # We reorganize to: group-path/artifact/version/file
            if [ -d "$GRADLE_USER_HOME/caches/modules-2/files-2.1" ]; then
              cd "$GRADLE_USER_HOME/caches/modules-2/files-2.1"
              for group in *; do
                [ -d "$group" ] || continue
                groupPath=$(echo "$group" | tr '.' '/')
                for artifact in "$group"/*; do
                  [ -d "$artifact" ] || continue
                  artName=$(basename "$artifact")
                  for ver in "$artifact"/*; do
                    [ -d "$ver" ] || continue
                    verName=$(basename "$ver")
                    destDir="$TMPDIR/deps/m2/$groupPath/$artName/$verName"
                    mkdir -p "$destDir"
                    find "$ver" -type f -exec cp {} "$destDir/" \;
                  done
                done
              done

            fi

            # Handle variant redirects: Gradle stores some JARs under
            # a version directory that differs from the JAR filename.
            # For example, guava-33.5.0-jre.jar is stored under the
            # 33.5.0-android version (due to Gradle Module Metadata
            # variant selection). When POM-based resolution looks up
            # the jre variant, it expects a 33.5.0-jre directory.
            # Create copies under the JAR's version so both paths work.
            cd "$TMPDIR/deps/m2"
            find . -name '*.jar' | while read -r jarPath; do
              dir=$(dirname "$jarPath")
              dirVer=$(basename "$dir")
              jarFile=$(basename "$jarPath" .jar)
              artDir=$(basename "$(dirname "$dir")")
              jarVer="''${jarFile#"$artDir"-}"
              if [ -n "$jarVer" ] && [ "$jarVer" != "$dirVer" ] && [ "$jarVer" != "$jarFile" ]; then
                altDir="$(dirname "$dir")/$jarVer"
                if [ ! -d "$altDir" ]; then
                  mkdir -p "$altDir"
                  cp "$dir"/* "$altDir/"
                fi
              fi
            done

            cd $TMPDIR

            # Preserve the node-gradle plugin's cached Node.js binaries.
            # The plugin (v3.1.1) stores downloads in each project's
            # .gradle/nodejs/ directory, not in $GRADLE_USER_HOME.
            mkdir -p deps/nodejs
            find $TMPDIR/src-work -path '*/.gradle/nodejs' -type d | while read -r nd; do
              cp -rn "$nd"/* deps/nodejs/ 2>/dev/null || true
            done
            # Also check $HOME/.gradle/nodejs and $GRADLE_USER_HOME.
            for d in "$HOME/.gradle/nodejs" "$GRADLE_USER_HOME/.gradle/nodejs"; do
              if [ -d "$d" ]; then
                cp -rn "$d"/* deps/nodejs/ 2>/dev/null || true
              fi
            done

            # Collect node_modules.
            mkdir -p deps/node_modules
            cp -r src-work/src/takserver-core/src/main/webapp-angular/node_modules \
              deps/node_modules/takserver-core-angular
            cp -r src-work/src/federation-hub-ui/src/main/webapp-angular/node_modules \
              deps/node_modules/fedhub-angular
            cp -r src-work/src/takserver-tool-ui/node_modules \
              deps/node_modules/tool-ui

            # Remove non-deterministic npm metadata.
            find deps/node_modules -name '.package-lock.json' -delete

            # Package as a deterministic tarball.
            tar \
              --sort=name \
              --mtime='1970-01-01' \
              --owner=0 --group=0 --numeric-owner \
              -C deps -cf - . \
              | zstd -o $out
          '';
        };

        # Gradle init script that redirects all repositories to the local
        # Maven repository extracted from the deps FOD. This replaces
        # --offline mode, which requires Gradle's own index files.
        localRepoInit = pkgs.writeText "local-repo.gradle" ''
          beforeSettings {
            it.pluginManagement {
              repositories.clear()
              repositories {
                maven {
                  url = uri(System.getProperty('takLocalRepo'))
                  metadataSources {
                    mavenPom()
                    artifact()
                  }
                }
              }
            }
          }
          allprojects {
            buildscript {
              repositories.clear()
              repositories {
                maven {
                  url = uri(System.getProperty('takLocalRepo'))
                  metadataSources {
                    mavenPom()
                    artifact()
                  }
                }
              }
            }
            repositories.clear()
            repositories {
              maven {
                url = uri(System.getProperty('takLocalRepo'))
                metadataSources { artifact() }
              }
            }
          }
          // After all projects are evaluated (plugins applied), clear
          // repositories again. The node-gradle plugin adds an ivy
          // repository for org.nodejs during plugin application, which
          // causes resolution failures in the sandbox (no network).
          gradle.projectsEvaluated {
            rootProject.allprojects { proj ->
              proj.repositories.clear()
              proj.repositories {
                maven {
                  url = uri(System.getProperty('takLocalRepo'))
                  metadataSources {
                    mavenPom()
                    artifact()
                  }
                }
              }
            }
          }
        '';

        # Phase 2: Offline build producing deployable JARs and WARs.
        takserver = pkgs.stdenv.mkDerivation {
          pname = "takserver";
          inherit version src;

          nativeBuildInputs = [
            jdk
            gradle
            nodejs22
            pkgs.git
            pkgs.zstd
            pkgs.zip
            pkgs.patchelf
          ];

          buildInputs = [
            pkgs.stdenv.cc.cc.lib
            pkgs.zlib
          ];

          # Disable the nixpkgs Gradle setup hooks -- we manage the
          # Gradle invocation, repository configuration, and offline
          # mode ourselves.
          dontUseGradleConfigure = true;
          dontUseGradleBuild = true;
          dontUseGradleCheck = true;

          buildPhase = ''
            export HOME=$TMPDIR
            export GRADLE_USER_HOME=$TMPDIR/gradle-home
            mkdir -p $GRADLE_USER_HOME

            # Restore pre-fetched dependencies from tarball.
            mkdir -p $TMPDIR/deps-extracted
            zstd -d ${deps} -o $TMPDIR/deps.tar
            tar xf $TMPDIR/deps.tar -C $TMPDIR/deps-extracted
            rm $TMPDIR/deps.tar

            # Source is read-only; copy to writable location.
            cp -r . $TMPDIR/build
            chmod -R u+w $TMPDIR/build
            cd $TMPDIR/build

            # Fake git repository for grgit version detection.
            git init .
            git config user.email "nix@localhost"
            git config user.name "nix"
            git add -A
            git commit -m "build" --allow-empty
            git tag "${fullVersion}"

            # Restore pre-fetched node_modules.
            cp -r $TMPDIR/deps-extracted/node_modules/takserver-core-angular \
              src/takserver-core/src/main/webapp-angular/node_modules
            cp -r $TMPDIR/deps-extracted/node_modules/fedhub-angular \
              src/federation-hub-ui/src/main/webapp-angular/node_modules
            cp -r $TMPDIR/deps-extracted/node_modules/tool-ui \
              src/takserver-tool-ui/node_modules
            chmod -R u+w \
              src/takserver-core/src/main/webapp-angular/node_modules \
              src/federation-hub-ui/src/main/webapp-angular/node_modules \
              src/takserver-tool-ui/node_modules

            # Fix shebangs in node_modules/.bin scripts. The Nix build
            # sandbox does not have /usr/bin/env, so scripts with
            # #!/usr/bin/env node must be patched to use the absolute
            # path to the Nix-provided node.
            patchShebangs src/takserver-core/src/main/webapp-angular/node_modules
            patchShebangs src/federation-hub-ui/src/main/webapp-angular/node_modules
            patchShebangs src/takserver-tool-ui/node_modules

            # Set up the local flatDir for lib/ JARs (if any exist).
            mkdir -p src/lib

            cd src

            # Fix quoted version in gradle.properties. The upstream source
            # defines jakarta_servlet_api_version = '6.0.0' with literal
            # single quotes, which become part of the version string.
            sed -i "s/jakarta_servlet_api_version = '6.0.0'/jakarta_servlet_api_version = 6.0.0/" gradle.properties

            # Restore the node-gradle plugin's cached Node.js binaries
            # into each project's .gradle/nodejs/ directory.
            if [ -d "$TMPDIR/deps-extracted/nodejs" ]; then
              for proj in takserver-core federation-hub-ui takserver-tool-ui; do
                mkdir -p "$proj/.gradle/nodejs"
                cp -r "$TMPDIR/deps-extracted/nodejs"/* "$proj/.gradle/nodejs/" 2>/dev/null || true
              done
            fi

            # Patch ELF binaries for NixOS. The Nix sandbox has no
            # /lib64/ld-linux-x86-64.so.2, so pre-built Linux binaries
            # (protoc plugins, Node.js) must be patched.
            interpreter=$(cat $NIX_CC/nix-support/dynamic-linker)
            rpath="${pkgs.stdenv.cc.cc.lib}/lib:${pkgs.zlib}/lib"
            find $TMPDIR/deps-extracted/m2 -name '*.exe' -o -name 'protoc-*' | while read -r bin; do
              if file "$bin" | grep -q 'ELF'; then
                chmod +x "$bin"
                patchelf --set-interpreter "$interpreter" --set-rpath "$rpath" "$bin" 2>/dev/null || true
              fi
            done
            # Patch the node-gradle cached Node.js binaries.
            find . -path '*/.gradle/nodejs/*' -type f | while read -r bin; do
              if file "$bin" | grep -q 'ELF'; then
                chmod +x "$bin"
                patchelf --set-interpreter "$interpreter" --set-rpath "$rpath" "$bin" 2>/dev/null || true
              fi
            done

            # Build using the local Maven repository from the deps FOD.
            # The localRepoInit script redirects all Gradle repositories
            # to the pre-fetched artifacts. The offlineBuildInit script
            # disables Node.js download and ensures deterministic archives.
            gradle --no-daemon \
              --init-script ${localRepoInit} \
              --init-script ${offlineBuildInit} \
              -DtakLocalRepo=file://$TMPDIR/deps-extracted/m2 \
              :takserver-core:bootWar \
              :takserver-core:bootJar \
              :takserver-schemamanager:shadowJar \
              :takserver-usermanager:shadowJar \
              :takserver-plugin-manager:bootJar \
              :takserver-retention:bootJar \
              :federation-hub-broker:bootJar \
              :federation-hub-policy:bootJar \
              :federation-hub-ui:bootWar \
              :federation-hub-ui:shadowJar \
              -x test
          '';

          installPhase = ''
            cd $TMPDIR/build/src
            mkdir -p $out/lib/federation-hub

            cp takserver-core/build/libs/takserver-core-*.war $out/lib/takserver.war

            # The takserver-plugins and takserver-war JARs inside the WAR
            # both contain tak.server.plugins.PluginDataApi -- an interface
            # and a concrete REST controller respectively. PropertiesLauncher
            # does not respect classpath.idx ordering, so if the plugins JAR
            # is loaded first, Spring fails with InstantiationError trying to
            # instantiate the interface. Fix by removing the interface class
            # from the plugins JAR inside the WAR. The interface is only
            # needed by plugin implementations running in the plugin-manager
            # process (takserver-pm.jar), not in the WAR processes.
            #
            # Spring Boot requires nested JARs to be stored uncompressed
            # (STORED) in the WAR so the classloader can read individual
            # entries. Use zip -0 to preserve this.
            (
              cd $TMPDIR
              mkdir -p war-fix && cd war-fix
              jar xf $out/lib/takserver.war WEB-INF/lib/takserver-plugins-${fullVersion}.jar
              mkdir plugins-fix && cd plugins-fix
              jar xf ../WEB-INF/lib/takserver-plugins-${fullVersion}.jar
              rm -f tak/server/plugins/PluginDataApi.class
              jar cf ../WEB-INF/lib/takserver-plugins-${fullVersion}.jar .
              cd $TMPDIR/war-fix
              # Update the WAR with the patched JAR stored uncompressed.
              zip -0 $out/lib/takserver.war WEB-INF/lib/takserver-plugins-${fullVersion}.jar
              cd $TMPDIR && rm -rf war-fix
            )

            cp takserver-core/build/libs/takserver-core-*.jar $out/lib/takserver.jar

            cp takserver-schemamanager/build/libs/schemamanager-*-uber.jar \
              $out/lib/SchemaManager.jar
            cp takserver-usermanager/build/libs/UserManager-*-all.jar \
              $out/lib/UserManager.jar

            cp takserver-plugin-manager/build/libs/takserver-plugin-manager-*.jar \
              $out/lib/takserver-pm.jar
            cp takserver-retention/build/libs/takserver-retention-*.jar \
              $out/lib/takserver-retention.jar

            cp federation-hub-broker/build/libs/federation-hub-broker-*.jar \
              $out/lib/federation-hub/federation-hub-broker.jar
            cp federation-hub-policy/build/libs/federation-hub-policy-*.jar \
              $out/lib/federation-hub/federation-hub-policy.jar
            cp federation-hub-ui/build/libs/federation-hub-ui-*.war \
              $out/lib/federation-hub/federation-hub-ui.war
            cp federation-hub-ui/build/libs/federation-hub-manager-*.jar \
              $out/lib/federation-hub/federation-hub-manager.jar
          '';
        };

        # Linux package set for the Docker image. Docker containers run
        # Linux regardless of the build host, so the image contents must
        # target a Linux system matching the container architecture.
        linuxSystem =
          if system == "x86_64-darwin" || system == "x86_64-linux"
          then "x86_64-linux"
          else "aarch64-linux";
        linuxPkgs = import nixpkgs { system = linuxSystem; };
        linuxJdk = linuxPkgs.jdk17;

        # Docker image containing the TAK Server runtime. Built with
        # streamLayeredImage so no Docker daemon is needed at build time.
        # Usage:
        #   nix build '.#takserver-image'
        #   ./result | docker load
        # Use the host dockerTools so the streamer script runs on macOS,
        # but all image contents come from linuxPkgs.
        takserver-image = pkgs.dockerTools.streamLayeredImage {
          name = "takserver";
          tag = fullVersion;

          contents = [
            linuxPkgs.bashInteractive
            linuxPkgs.coreutils
            linuxPkgs.gnused
            linuxPkgs.gnugrep
            linuxPkgs.findutils
            linuxPkgs.gawk
            linuxPkgs.gnutar
            linuxPkgs.openssl
            linuxPkgs.procps
            linuxJdk
          ];

          extraCommands = ''
            mkdir -p opt/tak/{certs,data,db-utils,utils,logs,lib}

            # Built artifacts (platform-independent JARs/WARs).
            cp ${takserver}/lib/takserver.war opt/tak/
            cp ${takserver}/lib/takserver-pm.jar opt/tak/
            cp ${takserver}/lib/takserver-retention.jar opt/tak/
            cp ${takserver}/lib/SchemaManager.jar opt/tak/db-utils/
            cp ${takserver}/lib/UserManager.jar opt/tak/utils/

            # Certificate generation scripts from source.
            cp -r ${src}/src/takserver-core/scripts/certs/* opt/tak/certs/
            chmod +x opt/tak/certs/*.sh

            # Configuration files from source.
            cp ${src}/src/takserver-core/example/CoreConfig.example.xml opt/tak/
            cp ${src}/src/takserver-core/example/TAKIgniteConfig.example.xml opt/tak/
            cp ${src}/src/takserver-core/scripts/setenv.sh opt/tak/

            # Retention service configuration.
            mkdir -p opt/tak/conf/retention
            cp ${./docker/retention-policy.yml} opt/tak/conf/retention/retention-policy.yml
            cp ${./docker/retention-service.yml} opt/tak/conf/retention/retention-service.yml
            cp ${./docker/mission-archiving-config.yml} opt/tak/conf/retention/mission-archiving-config.yml

            # Entrypoint script.
            cp ${./docker/entrypoint.sh} opt/tak/entrypoint.sh
            chmod +x opt/tak/entrypoint.sh
          '';

          config = {
            Env = [
              "PATH=/bin:${linuxJdk}/bin"
              "JAVA_HOME=${linuxJdk}"
              "IGNITE_HOME=/opt/tak"
            ];
            WorkingDir = "/opt/tak";
            Entrypoint = [ "/bin/bash" "/opt/tak/entrypoint.sh" ];
            ExposedPorts = {
              "8089/tcp" = {};
              "8443/tcp" = {};
              "8444/tcp" = {};
              "8446/tcp" = {};
              "9000/tcp" = {};
              "9001/tcp" = {};
            };
          };
        };

        # Development tools used.
        devTools = [
          pkgs.kubectl
          pkgs.crane
          pkgs.xc
          pkgs.openssl
          pkgs.zip
        ];
      in
      {
        packages = {
          inherit deps takserver takserver-image;
          default = takserver;
        };

        # `nix develop` provides a shell containing required tools.
        devShells.default = pkgs.mkShell {
          buildInputs = devTools;
        };
      }
    );
}
