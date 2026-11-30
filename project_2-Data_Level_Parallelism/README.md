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
             [--image results/frame.ppm]
```

| Parametro | Descripción | Default |
|--------|-------------|---------|
| `--width W` | Ancho de la imagen en píxeles | 100 |
| `--height H` | Alto de la imagen en píxeles | 100 |
| `--model NAME` | Estrategia: `sequential`, `simd` (AVX2), `cuda`, `fpga` o `all` | `sequential` |
| `--runs N` | Número de ejecuciones medidas | 10 |
| `--warmup N` | Ejecuciones descartadas antes de medir | 1 |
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
el color RGB. No se incluye FPGA en `--model all`, ya que requiere hardware
externo; ejecútala explícitamente con `--model fpga`.

Los fallos del puente se reportan como `FpgaRendererError` con un código
`FpgaErrorCode`: entrada Q16.16 inválida, hardware/dispositivo no disponible,
timeout del mailbox, timeout del acelerador, `protocol_error` del RTL o fallo
de transporte/formato de respuesta.

`--model all` ejecuta todos los modelos disponibles en el benchmark (actualmente
`sequential` y `simd`). Cada modelo conserva su último frame medido; al terminar,
el programa compara el color RGB de cada píxel entre modelos y falla si encuentra
alguna diferencia.

Por defecto, cada modelo escribe su CSV en `results/<modelname>_benchmark.csv`
(por ejemplo `results/sequential_benchmark.csv` y `results/simd_benchmark.csv`).
Al usar `--model all`, también crea `results/summary_benchmark.csv`: `sequential`
aparece como baseline y `simd` como experimento. El summary incluye el speedup
respecto al promedio secuencial y el porcentaje de mejora; un porcentaje negativo
indica que SIMD fue más lento. También se crea una copia con timestamp de cada
CSV en `results/log/`. Si se pasa `--output`, para un solo modelo se usa esa ruta
exacta; con `all`, se usa el directorio de esa ruta y se conservan los nombres
`<modelname>_benchmark.csv` y `summary_benchmark.csv`.

### Graficar tiempos por frame

El programa `plot_benchmark` lee los CSV de ejecuciones de `sequential` y
`simd` y genera un gráfico SVG con el tiempo de cada frame medido y la media
de cada modelo. No requiere dependencias externas. El SVG por defecto queda en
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

### Ejemplos de ejecución

Ejecuta los comandos desde la raíz de `project_2-Data_Level_Parallelism/`.
El argumento `--model all` corre `sequential` y `simd`, guarda un CSV por
modelo y compara los colores de los últimos frames.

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

El barrido predeterminado ejecuta 256², 512², 1024² y 2048² píxeles, con 10
warmups descartados y 200 repeticiones medidas por tamaño:

```bash
bash scripts/run_cuda_sweep.sh
```

Se pueden indicar ejecutable, carpeta de resultados, repeticiones y warmups:

```bash
bash scripts/run_cuda_sweep.sh build-cuda/ray_tracing/rt_benchmark \
    results/cuda_sweep 200 10
```

Cada resolución guarda CSVs de los tres modelos, `summary_benchmark.csv` y
`cuda_phases.csv` en su propio directorio. Se captura el modelo de GPU y la
versión del driver/toolkit en `hardware.txt`.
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

