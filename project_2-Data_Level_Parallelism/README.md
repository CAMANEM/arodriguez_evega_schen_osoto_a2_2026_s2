# Proyecto 2 — Data-Level Parallelism: Ray Tracing

Framework experimental de paralelismo a nivel de datos aplicado al problema de Ray Tracing,
implementado con cuatro estrategias: secuencial (baseline), SIMD (AVX2), GPU (CUDA) y FPGA.

## Estructura del proyecto

```
project_2-Data_Level_Parallelism/
├── docs/                   Documentación técnica: diagramas, decisiones de diseño, etc
├── shared/                 Utilidades y configuración compartidas por todas las estrategias
│   ├── include/
│   │   ├── geometry/       Tipos base: Ray, Vector3, Sphere, Scene
│   │   ├── utils/          Timer, Metrics, image_io
│   │   └── config/         Parámetros globales del ray tracer (resolución, profundidad de rayo, etc.)
│   └── src/
│       └── utils/          Implementaciones de utilidades compartidas
├── ray_tracing/            Benchmark principal: todas las estrategias DLP sobre el mismo problema
│   ├── include/core/
│   │   ├── strategies/     Interfaces y cabeceras de cada renderer (Sequential, SIMD, CUDA, FPGA)
│   │   └── camera/         Lógica de cámara
│   ├── src/
│   │   ├── core/           Implementaciones .cpp de cada renderer y punto de entrada del benchmark
│   │   └── cuda/           Kernel CUDA (.cu), compilado con nvcc
│   └── data/               CSVs y resultados generados en tiempo de ejecución
├── fpga/                   Acelerador FPGA
│   ├── isa/                Especificación del ISA mínimo del acelerador (opcodes, registros, encoding)
│   ├── rtl/
│   │   ├── src/            Módulos RTL en Verilog/VHDL
│   │   └── top/            Wrapper top-level (pines, PLL, glue logic)
│   ├── hls/                Fuentes HLS (Vivado HLS / Intel HLS), si se utiliza
│   ├── constraints/        Restricciones de timing y asignación de pines (.qsf / .xdc)
│   ├── sim/                Testbenches de simulación RTL
│   └── scripts/            Scripts de síntesis, place & route y generación de bitstream
├── results/                Archivos de salida de ejecuciones (imágenes, CSVs, logs de profiling)
├── scripts/                Scripts de automatización de ejecuciones y barridos de parámetros
└── paper/                  Artículo en formato IEEE Transactions
```

## Compilación y ejecución

### Compilación

Ejecuta los comandos desde la raíz de `project_2-Data_Level_Parallelism/`.
Usa solo una de estas opciones para configurar y compilar.

#### Opción A: Ninja

Requiere Ninja instalado. El preset `benchmark` lo configura:

```powershell
cmake --preset benchmark
cmake --build --preset benchmark
```

El ejecutable queda en `build/ray_tracing/rt_benchmark.exe`.

#### Opción B: MinGW Makefiles

Requiere w64devkit. Si está instalado en otra ruta, ajusta `PATH` y
`CMAKE_CXX_COMPILER`:

```powershell
$env:PATH = "C:\raylib\w64devkit\bin;$env:PATH"
cmake -S . -B build-mingw -G "MinGW Makefiles" -DCMAKE_CXX_COMPILER="C:/raylib/w64devkit/bin/g++.exe" -DCMAKE_BUILD_TYPE=Release
cmake --build build-mingw
```

El ejecutable queda en `build-mingw/ray_tracing/rt_benchmark.exe`.

### Uso

```
rt_benchmark [--width W] [--height H] [--runs N] [--warmup N]
             [--model sequential|simd|cuda|fpga|all] [--output results/benchmark.csv]
             [--fpga-lanes 2|4] [--image results/frame.ppm]
```

| Parametro | Descripción | Default |
|--------|-------------|---------|
| `--width W` | Ancho de la imagen en píxeles | 100 |
| `--height H` | Alto de la imagen en píxeles | 100 |
| `--model NAME` | Estrategia: `sequential`, `simd` (AVX2), `cuda`, `fpga` o `all` | `sequential` |
| `--runs N` | Número de ejecuciones medidas | 10 |
| `--warmup N` | Ejecuciones descartadas antes de medir | 1 |
| `--fpga-lanes N` | Lanes que se registran en la metadata FPGA (`2` o `4`); debe coincidir con el SOF cargado | 2 |
| `--output PATH` | Ruta base para CSVs; con `all`, se usa su directorio | `results/benchmark.csv` |
| `--image PATH` | Guarda el último frame como PPM; con `all`, genera un archivo por modelo | (desactivado) |

La variable paralelizable son los `rayos (N) = width × height`. Por lo tanto, para evaluar escalabilidad se recomienda alterar el valor de `--width` y `--height` entre ejecuciones.

La estrategia `simd` procesa cuatro rayos por bloque con AVX2. Requiere un CPU
compatible con AVX2 y deja los píxeles sobrantes al final de cada fila al kernel
escalar. La estrategia secuencial continúa siendo la opción predeterminada.
Consulta la [guía de intrinsics AVX](docs/simd_intrinsics.md) para ver cómo
funciona cada instrucción vectorial usada por el renderer.

La estrategia `fpga` requiere una DE1-SoC conectada por USB-Blaster y
`quartus_stp` disponible en el `PATH` (o indicado por `DLP_QUARTUS_STP`).
El renderer envía el frame en lotes row-major de hasta cuatro rayos mediante
Virtual JTAG, informa por separado la latencia de transporte y los ciclos
internos acumulados, y recupera el índice del círculo ganador para reconstruir
el color RGB. Por defecto FPGA se excluye de `--model all` porque requiere una
DE1-SoC conectada. Para incluirlo en la comparación común con baseline y
verificación RGB, usa `--model all --include-fpga`; para ejecutarlo solo, usa
`--model fpga`.
La FPGA no reporta automáticamente cuántos lanes tiene el bitstream cargado.
Indica `--fpga-lanes 2` o `--fpga-lanes 4` para que speedup/eficiencia y CSV
usen la metadata correcta.

Para una comparación pareada de los bitstreams de dos y cuatro lanes, compila
la variante correspondiente y programa un SOF a la vez. Ejecuta los mismos
parámetros y guarda cada corrida en un directorio separado:

```bash
mkdir -p results/final/2lane/log results/final/4lane/log
DLP_QUARTUS_STP=quartus_stp build/ray_tracing/rt_benchmark \
  --model all --include-fpga --fpga-lanes 2 --width 8 --height 8 \
  --warmup 0 --runs 3 --output results/final/2lane/benchmark.csv
# Programa output_files_4lane/ray_tracing_accel_4lane.sof antes de esta corrida.
DLP_QUARTUS_STP=quartus_stp build/ray_tracing/rt_benchmark \
  --model all --include-fpga --fpga-lanes 4 --width 8 --height 8 \
  --warmup 0 --runs 3 --output results/final/4lane/benchmark.csv
```

Los dos directorios conservan los mismos resultados secuencial/SIMD como
baseline. Compara los CSV de FPGA solo después de comprobar coincidencia RGB y
registrar que cada `--fpga-lanes` coincide con el SOF programado. La prueba
8×8 es una muestra inicial; aumenta la resolución solo tras confirmar que
tiempo de ejecución y transferencia JTAG son manejables.

La prueba física de JTAG y opcodes se ejecuta con Quartus STP:

```bash
quartus_stp -t fpga/scripts/virtual_jtag_register_test.tcl
```

Para repetir el frame FPGA/CPU/SIMD/CUDA archivado, desde la raíz del proyecto:

```bash
DLP_QUARTUS_STP=quartus_stp build-cuda/ray_tracing/rt_benchmark \
    --model all --include-fpga --width 17 --height 19 \
    --warmup 1 --runs 3 \
    --output results/fpga_validation/17x19/benchmark.csv
```

La validación realizada el 2026-12-02 produjo coincidencia RGB exacta en 323
píxeles. Los CSV y resúmenes están en
[`results/fpga_validation/17x19/`](results/fpga_validation/17x19/). El tiempo
end-to-end incluye el camino host/JTAG y no equivale al tiempo puro del datapath;
los ciclos FPGA se registran por separado.

Los fallos del puente se reportan como `FpgaRendererError` con un código
`FpgaErrorCode`: entrada Q16.16 inválida, hardware/dispositivo no disponible,
timeout del mailbox, timeout del acelerador, `protocol_error` del RTL o fallo
de transporte/formato de respuesta.

`--model all` ejecuta secuencial y SIMD, además de CUDA si se compiló con
`DLP_ENABLE_CUDA`. Si se pasa `--include-fpga`, también incluye la DE1-SoC.
Los modelos ejecutados en conjunto comparan el color RGB de cada píxel del
último frame y el benchmark falla si encuentra alguna diferencia.

Cada ejecución genera archivos separados por modelo:

- `<modelname>_benchmark.csv`: una fila por medición end-to-end.
- `<modelname>_summary.csv`: media, desviación estándar, mínimo y máximo; para
    FPGA también media de latencia JTAG y ciclos hardware.
- `summary_benchmark.csv` con `--model all`: comparación contra la media
    secuencial, speedup, mejora porcentual y eficiencia con la unidad de
    paralelismo declarada por modelo.
- `cuda_phases.csv` para CUDA: tiempos de H2D, kernel y D2H, separados del tiempo
    end-to-end.

Las filas de muestras incluyen `fpga_jtag_latency_ms` y
`fpga_hardware_cycles`; quedan vacías para modelos distintos de FPGA. En una
comparación con `--include-fpga`, ambos se guardan por ejecución y el resumen
estadístico los agrega por frame.

Los CSV registran resolución, rayos, warmups, repeticiones, scope, timestamp UTC,
revisión Git/estado dirty, compilador, configuración de build, hardware y
parámetros del modelo. La CPU se detecta en Linux; `DLP_CPU_MODEL` permite
proporcionar explícitamente el nombre si el sistema no expone `/proc/cpuinfo`.
La eficiencia es específica de cada arquitectura: SIMD usa cuatro lanes AVX2,
CUDA reporta multiprocesadores de la GPU y FPGA reporta lanes de rayo realmente
concurrentes, no la capacidad del lote. No interpretes esos valores como una
clasificación directa entre arquitecturas distintas. Los CSV con timestamp se
guardan también bajo `results/log/`. Si se pasa `--output`, para un solo modelo
se usa esa ruta como CSV de muestras; con `all`, se usa su directorio para los
archivos anteriores.

### Graficar tiempos por frame

El programa `plot_benchmark` lee CSV de muestras de dos o más modelos y genera
un gráfico SVG con el tiempo de cada frame medido y la media de cada modelo.
No requiere dependencias externas. El SVG por defecto queda en
`results/plots/benchmark_times.svg`.

Después de compilar el proyecto, ejecútalo desde su raíz:

```powershell
.\build\plot_benchmark.exe results\sequential_benchmark.csv results\simd_benchmark.csv
```

Si compilaste con MinGW Makefiles, usa:

```powershell
.\build-mingw\plot_benchmark.exe results\sequential_benchmark.csv results\simd_benchmark.csv
```

Se puede indicar una ruta de salida opcional como tercer argumento:
`plot_benchmark sequential.csv simd.csv salida.svg`.

Para graficar tres o más modelos, indica la salida con `--output`:
`plot_benchmark --output todos.svg sequential.csv simd.csv cuda.csv`.

### Ejemplos de ejecución

Ejecuta los comandos desde la raíz de `project_2-Data_Level_Parallelism/`.
El argumento `--model all` corre secuencial y SIMD, además de CUDA si está
habilitado. Para incluir FPGA en la comparación, añade `--include-fpga` y
asegura que la placa y JTAG estén disponibles.

#### Con Ninja

Todos los modelos (1000 × 1000, 10 ejecuciones):

```powershell
.\build\ray_tracing\rt_benchmark.exe --model all --width 1000 --height 1000 --runs 10 --warmup 10
```

#### 200 ejecuciones y PPM por modelo

```powershell
.\build\ray_tracing\rt_benchmark.exe --model all --width 100 --height 100 --runs 200 --warmup 10 --image results\frame.ppm
```

Prueba de correctitud:

```powershell
ctest --test-dir build --output-on-failure
```

#### Con MinGW Makefiles

Todos los modelos (1000 × 1000, 10 ejecuciones):

```powershell
.\build-mingw\ray_tracing\rt_benchmark.exe --model all --width 1000 --height 1000 --runs 10 --warmup 10
```

200 ejecuciones y un PPM por modelo:

```powershell
.\build-mingw\ray_tracing\rt_benchmark.exe --model all --width 1000 --height 1000 --runs 200 --warmup 10 --image results\frame.ppm
```

Prueba de correctitud:

```powershell
ctest --test-dir build-mingw --output-on-failure
```

Los comandos de 200 ejecuciones guardan los últimos frames como
`results/frame_sequential.ppm` y `results/frame_simd.ppm`. Los CSV quedan en
`results/sequential_benchmark.csv`, `results/simd_benchmark.csv` y
`results/summary_benchmark.csv`.

## CUDA: compilación, escalabilidad y perfilado

En Linux con CUDA Toolkit, configura el target para la GTX 1050 (compute
capability 6.1) y ejecuta la prueba en hardware real:

```bash
cmake -S . -B build-cuda -DCMAKE_BUILD_TYPE=Release \
    -DDLP_ENABLE_CUDA=ON -DDLP_CUDA_ARCHITECTURE=61
cmake --build build-cuda --parallel
ctest --test-dir build-cuda --output-on-failure -R cuda_correctness
```

La prueba compara colores exactamente contra el baseline en 17x19, 31x33,
16x16 y 1x1. Los bloques CUDA se mantienen en 16x16, con descarte de hilos
fuera de los límites. `--model cuda` ejecuta solo CUDA y `--model all` incluye
secuencial, SIMD y CUDA, compara sus frames y calcula el speedup contra el
promedio secuencial.

Cada CSV de benchmark contiene modelo, rayos, ancho, alto, warmups, repeticiones
y tiempos end-to-end por ejecución. CUDA genera además `cuda_phases.csv` con
tiempos por eventos CUDA para H2D, kernel y D2H, bytes de cada transferencia y
su tasa efectiva en GB/s. El wall time incluye la llamada completa al renderer
(reservas, copias, lanzamiento/sincronización y conversión de salida); las
fases CUDA solo miden las copias indicadas y el kernel. La copia H2D corresponde
a la escena, mientras que cámara y parámetros escalares se pasan como
argumentos del kernel. La tasa H2D de esta escena pequeña está dominada por el
costo fijo de transferencia y no debe interpretarse como el ancho de banda
máximo de PCIe.

El barrido multirresolución usa la lista versionada
[`scripts/fpga_sweep_resolutions.txt`](scripts/fpga_sweep_resolutions.txt):
17×19, 32×32, 64×64, 128×128 y 256×256. Ejecuta un warmup y tres
repeticiones por defecto; ambos parámetros son iguales para todos los modelos
y resoluciones. Los CSV y logs se conservan bajo
`results/fpga_validation/sweeps/<timestamp>/<W>x<H>/`, sin reemplazar la
validación física previamente archivada.

```bash
python3 scripts/fpga_sweep.py
```

Se pueden indicar ejecutable, carpeta de resultados (debe ser nueva),
repeticiones y warmups:

```bash
python3 scripts/fpga_sweep.py build-cuda/ray_tracing/rt_benchmark \
    results/fpga_validation/my_sweep 3 1
```

`DLP_SWEEP_RESOLUTIONS` acepta pares `WIDTHxHEIGHT` separados por espacios.
Se puede escoger un subconjunto para una validación física inicial:

```bash
DLP_SWEEP_RESOLUTIONS="17x19 32x32" DLP_SWEEP_MODEL=all \
    DLP_SWEEP_INCLUDE_FPGA=1 python3 scripts/fpga_sweep.py \
    --fpga-lanes 4 --fpga-sof-id "sha256:SOF_CHECKSUM" \
    --confirm-fpga-sof
```

FPGA se excluye por defecto. `DLP_SWEEP_INCLUDE_FPGA=1` requiere una DE1-SoC
conectada y Quartus STP/USB-Blaster disponible, y se combina con
`DLP_SWEEP_MODEL=all` para comparar y verificar cada frame contra los otros
modelos. Toda campaña FPGA exige `--fpga-lanes 2` o `--fpga-lanes 4`; también
se puede definir `DLP_SWEEP_FPGA_LANES`. Informa opcionalmente la revisión,
nombre o checksum del bitstream con `--fpga-sof-id` o
`DLP_SWEEP_FPGA_SOF_ID`; el identificador es obligatorio cuando se incluye
FPGA. Para una campaña verificada, usa `--confirm-fpga-sof` solo después de
comprobar en la placa que el SOF corresponde a los lanes declarados, e informa
su identificador. El runner no detecta automáticamente el bitstream. Si aún no
se conoce el SOF pero se autoriza una medición provisional, usa
`--assume-fpga-sof` sin identificador: metadata y CSV indicarán
`fpga_sof_verification_status=assumed` y
`fpga_sof_verified_by_operator=false`. Esa corrida no satisface el criterio de
SOF verificado del ticket y no debe presentarse como resultado final.
`DLP_FPGA_DEVICE` y `DLP_FPGA_CLOCK_MHZ` permiten
declarar el dispositivo y reloj (por defecto se usa el dispositivo del QSF y
50 MHz). Los valores se guardan en `sweep_metadata.json`, cada
`run_metadata.json`, los CSV FPGA por resolución y `sweep_summary.csv`; se
validan para que no cambien entre resoluciones. La declaración de lanes/SOF
no detecta por sí misma el bitstream programado. Toda campaña `--model all`
requiere que el ejecutable produzca secuencial, SIMD y CUDA; si también se
incluye FPGA, exige los cuatro modelos y falla si falta alguno. Usa una build
con CUDA habilitado para la campaña completa. Sin FPGA, no se necesita ni se
registra configuración FPGA. La ejecución física puede tardar mucho más que
CPU/GPU, especialmente en las resoluciones mayores; ajusta la lista o
runs/warmups para el tiempo de demostración. Si `quartus_stp` no está en
`PATH`, define
`DLP_QUARTUS_STP=/ruta/a/quartus_stp`. El wrapper `scripts/run_cuda_sweep.sh`
sigue disponible por compatibilidad y delega al mismo runner.

La campaña física verificada del 2026-12-04 está archivada en
[`results/final/4lane-verified-valid-subset-20261204/`](results/final/4lane-verified-valid-subset-20261204/).
Incluye secuencial, SIMD, CUDA y FPGA en 17×19, 32×32 y 64×64, un warmup,
tres repeticiones y comparación RGB exacta aprobada en cada resolución. Usa
el SOF de cuatro lanes con SHA-256
`13693b5a240581d0cffe32a3afe0abb0fca5e0158c60e170a72d7d31d1131636`.
La carpeta contiene muestras, logs, metadata, `sweep_summary.csv`,
`ray_counts.csv` y las cinco gráficas SVG. La resolución 64×64 se repitió en
una campaña independiente; ambas reportaron 124499 ciclos FPGA por frame.

También se intentó la lista completa. En 128×128 la FPGA difirió del baseline
en el píxel 2091; 256×256 no se ejecutó después de ese fallo. El intento fallido
se conserva en
[`results/final/4lane-rounded-verified-20261204/128x128/benchmark.log`](results/final/4lane-rounded-verified-20261204/128x128/benchmark.log).
La entrada FPGA usa Q16.16, mientras CPU/SIMD/CUDA calculan en `double`; la
cuantización puede cambiar la clasificación de rayos casi tangentes. Por eso
el resumen enlazado excluye 128×128 y no se extrapola a tamaños mayores. La
campaña cumple tres tamaños crecientes y el intento de ampliar quedó registrado,
pero no representa resultados correctos para las cinco resoluciones previstas.

Artefactos principales: [resumen y métricas](results/final/4lane-verified-valid-subset-20261204/sweep_summary.csv),
[rayos por resolución](results/final/4lane-verified-valid-subset-20261204/ray_counts.csv),
[tiempos](results/final/4lane-verified-valid-subset-20261204/frame_time.svg),
[speedup](results/final/4lane-verified-valid-subset-20261204/speedup.svg),
[throughput](results/final/4lane-verified-valid-subset-20261204/scalability.svg),
[latencia JTAG](results/final/4lane-verified-valid-subset-20261204/fpga_jtag_latency.svg)
y [ciclos FPGA](results/final/4lane-verified-valid-subset-20261204/fpga_hardware_cycles.svg).

El runner comprueba todas las filas, los tiempos y la coincidencia entre
estadísticas de muestras y resúmenes; rechaza CSV incompletos, configuraciones
incompatibles y modelos que falten entre resoluciones. Guarda `benchmark.log`,
`run_metadata.json` y `sweep_metadata.json` con comando, duración, revisión
Git, configuración del build, CPU/GPU y toolchain; en campañas FPGA registra
lanes declaradas, identificador SOF informado, confirmación del operador,
dispositivo y reloj configurado. `sweep_summary.csv` conserva las unidades de
paralelismo de cada arquitectura y la eficiencia calculada como
`speedup_vs_sequential / parallelism_units`, además de speedup y throughput.
Produce `sweep_summary.csv` (media, desviación, mínimo, máximo,
eficiencia, throughput y, por separado, latencia JTAG y ciclos hardware), además
de `ray_counts.csv`, que deja explícito N = W × H.

Las gráficas SVG (`frame_time.svg`, `speedup.svg`, `scalability.svg`) incluyen
barras de dispersión. FPGA genera además gráficas independientes para la
latencia JTAG end-to-end (`fpga_jtag_latency.svg`) y ciclos internos
(`fpga_hardware_cycles.svg`), sin mezclar unidades. Para probar el agregador
sin placa se puede ejecutar:

```bash
python3 -m unittest discover -s scripts/tests -v
```

El análisis reproducible de la corrida archivada está en
[`results/cuda_sweep/analysis.md`](results/cuda_sweep/analysis.md); úsalo como
fuente de resultados al redactar la sección de validación del paper.

Para capturar un frame con Nsight Systems y una ejecución de kernel con Nsight
Compute:

```bash
bash scripts/profile_cuda.sh build-cuda/ray_tracing/rt_benchmark \
    results/cuda_profile all
```

El script genera reportes `.nsys-rep` y `.ncu-rep` donde las herramientas estén
instaladas. Nsight Compute solicita las secciones `LaunchStats`, `Occupancy` y
`MemoryWorkloadAnalysis`; sus reportes permiten analizar registros, memoria
compartida, ocupación y tráfico de memoria sin inferir resultados que la
herramienta no haya medido. Para usar una sola herramienta, reemplaza `all` por
`systems` o `compute`. Si un profiler no está instalado o no coincide con el
toolkit, el script lo informa y no simula datos.

