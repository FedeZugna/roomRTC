#!/usr/bin/env bash
# scripts/calidad-build.sh — hook del proyecto para el workflow de calidad (plantilla).
#
# Qué tiene que hacer: instalar dependencias, compilar, correr los tests y generar el reporte
# de cobertura en la ruta que diga sonar-project.properties.
#
# Contrato con el workflow:
#   - Recibe las variables TAG (el tag) y OUT (carpeta de reportes).
#   - Todo lo que deje en $OUT se adjunta al Release del tag.
#   - Si termina con error: el build queda en rojo y Sonar NO se corre.
#   - Corre en ubuntu-24.04, que ya trae Python, Node, Java/Maven, Go, Rust, CMake y Docker.
#
# Cómo usarlo: poné tu lenguaje en LENGUAJE y ajustá ese bloque. Podés borrar los demás.
# Si el proyecto no compila ni tiene tests, borrá este archivo: Sonar analiza el código igual.
set -euo pipefail

LENGUAJE="rust"   # python | node | java-maven | go | rust | cmake | contenedor

# Corre comandos dentro de una imagen de Docker, con el repo montado en la misma ruta
# (así las rutas de cobertura y compile_commands.json coinciden con las que ve Sonar).
en_contenedor() {   # en_contenedor <imagen> <comandos>
  local imagen="$1"; shift
  docker run --rm -e TAG -e OUT -e DEBIAN_FRONTEND=noninteractive \
    -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    -v "$PWD:$PWD" -w "$PWD" "$imagen" \
    bash -euo pipefail -c "$1"$'\n''chown -R "$HOST_UID:$HOST_GID" .'
}

case "$LENGUAJE" in

  python)   # sonar: sonar.python.coverage.reportPaths=coverage.xml
    pip install -r requirements.txt pytest pytest-cov
    pytest --cov=. --cov-report=xml:coverage.xml --junitxml="$OUT/$TAG-tests.xml" \
      | tee "$OUT/$TAG-tests.txt"
    ;;

  node)     # sonar: sonar.javascript.lcov.reportPaths=coverage/lcov.info
    npm ci
    npx jest --coverage --coverageReporters=lcov --coverageReporters=text-summary \
      | tee "$OUT/$TAG-tests.txt"
    ;;

  java-maven)   # sonar: sonar.java.binaries=target/classes
                #        sonar.coverage.jacoco.xmlReportPaths=target/site/jacoco/jacoco.xml
    # Requiere el plugin jacoco-maven-plugin en el pom.xml
    mvn -B verify jacoco:report | tee "$OUT/$TAG-tests.txt"
    ;;

  go)       # sonar: sonar.go.coverage.reportPaths=coverage.out
    go test ./... -coverprofile=coverage.out | tee "$OUT/$TAG-tests.txt"
    go tool cover -func=coverage.out | tail -1 | tee "$OUT/$TAG-cobertura.txt"
    ;;

  rust)     # sonar: sonar.rust.lcov.reportPaths=lcov.info
            #        sonar.rust.clippy.enabled=false
            #        sonar.rust.clippyReport.reportPaths=clippy.json
    # sudo apt-get update && sudo apt-get install -y pkg-config libssl-dev   # si hace falta
    sudo apt-get update && sudo apt-get install -y pkg-config libssl-dev libgtk-3-dev \
      libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
      gstreamer1.0-plugins-base gstreamer1.0-plugins-good
    rustup component add clippy llvm-tools-preview
    cargo install cargo-llvm-cov --locked
    cargo llvm-cov --all-features --workspace --lcov --output-path lcov.info 2>&1 \
      | tee "$OUT/$TAG-tests.txt"
    test -s lcov.info || { echo "No se generó lcov.info" >&2; exit 1; }
    cargo llvm-cov report --summary-only | tee "$OUT/$TAG-cobertura.txt"
    cargo clippy --all-targets --all-features --message-format=json > clippy.json || true
    cp clippy.json "$OUT/$TAG-clippy.json"
    ;;

  cmake)    # C/C++ — sonar: sonar.cfamily.compile-commands=build/compile_commands.json
            #                sonar.coverageReportPaths=build/coverage.xml
    # sudo apt-get update && sudo apt-get install -y <librerías del proyecto>
    pipx install gcovr
    cmake -S . -B build -DCMAKE_BUILD_TYPE=Debug -DCMAKE_EXPORT_COMPILE_COMMANDS=ON \
      -DCMAKE_CXX_FLAGS=--coverage -DCMAKE_C_FLAGS=--coverage -DCMAKE_EXE_LINKER_FLAGS=--coverage
    cmake --build build -j"$(nproc)"
    ctest --test-dir build --output-on-failure | tee "$OUT/$TAG-tests.txt"
    gcovr --root . --object-directory build --exclude 'build/' --exclude 'tests/' \
      --sonarqube build/coverage.xml --print-summary | tee "$OUT/$TAG-cobertura.txt"
    ;;

  contenedor)   # Cuando el proyecto necesita otro sistema o versiones distintas a las del runner.
                # practice-sdd: replica ci.yml (Ubuntu 26.04, g++ 15, Qt 6.10) y usa `make test`,
                # que ya genera build/coverage.xml (--sonarqube) y el reporte HTML.
    en_contenedor ubuntu:26.04 '
      apt-get update
      apt-get install -y --no-install-recommends build-essential cmake git pkg-config ca-certificates gcovr \
        libopus-dev libopusfile-dev libxmp-dev libfluidsynth-dev libwavpack-dev libfreetype-dev \
        qt6-base-dev qt6-tools-dev qt6-l10n-tools qt6-multimedia-dev \
        libgl1-mesa-dev libgles2-mesa-dev libegl1-mesa-dev

      # Igual que install_assets() de installer.sh; sin esto se saltean los tests de SDL
      mkdir -p /var/nfs/assets /var/nfs/races /var/nfs/world
      cp -r client/assets/* /var/nfs/assets/
      cp -r server/races/* /var/nfs/races/
      cp -r server/world/* /var/nfs/world/

      # Mismos flags que ci.yml (CMake 4 vs yaml-cpp 0.8.0; SDL sin PipeWire),
      # más compile_commands.json para el análisis C++ de Sonar
      make test \
        EXTRA_GENERATE="-DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DSDL_PIPEWIRE=OFF -DCMAKE_EXPORT_COMPILE_COMMANDS=ON" \
        EXTRA_COMPILE="-j$(nproc)" 2>&1 | tee "$OUT/$TAG-tests.txt"

      # Resumen de cobertura para el Release (make test ya generó build/coverage.xml)
      gcovr --root . --object-directory build \
        --filter client/ --filter server/ --filter common/ --filter editor/ \
        --exclude-throw-branches --exclude-unreachable-branches \
        --print-summary -o /dev/null | tee "$OUT/$TAG-cobertura.txt"
    '
    # Sin estos dos archivos Sonar falla o no analiza C++: mejor cortar acá con un error claro
    test -s build/coverage.xml || { echo "No se generó build/coverage.xml" >&2; exit 1; }
    test -s build/compile_commands.json || { echo "No se generó build/compile_commands.json" >&2; exit 1; }
    ;;

  *)
    echo "Editá scripts/calidad-build.sh y elegí LENGUAJE (o borrá el archivo si no hay build)." >&2
    exit 1
    ;;
esac
