# DevKit

<img src="docs/images/logo.png" alt="" width="84" />

DevKit은 **ROS·Python·C++ 개발과 HPC 배포를 위한 워크스페이스 템플릿**입니다. Linux, WSL2, macOS에서 Docker로 개발 환경을 재현합니다. 같은 프로젝트를 OCI 아카이브 또는 Apptainer SIF로 빌드해 Linux에서 실행하거나 Slurm에 제출할 수 있습니다.

[![ROS 2 Humble · ROS 1 Noetic (legacy)](https://img.shields.io/badge/ROS-Humble%20%7C%20Noetic%20(legacy)-brightgreen.svg)](#ros와-호스트-지원)
[MIT-0](LICENSE)

[첫 실행](#시작하기) · [개발 명령](#일상-개발) · [지원 범위](#ros와-호스트-지원) · [배포](#oci와-sif로-배포) · [CI](#github-actions)

## 시작하기

호스트에 Docker Engine 또는 Docker Desktop, Compose v2 2.24+, BuildKit, GNU Make, Git, Python 3를 준비합니다. [호스트 요구 사항](docs/DEPENDENCIES.md)

1. 이 템플릿으로 프로젝트를 만들었다면 깨끗한 체크아웃에서 `make adopt NAME=my-robot`을 실행합니다. 이 명령은 Python 프로젝트와 Compose 프로젝트의 이름을 맞춥니다. [프로젝트 초기 설정과 파일 소유권](docs/GETTING_STARTED.md)
2. 팀 설정은 [`.env.example`](.env.example)에 기록합니다. `ENV=ros`는 ROS 개발 환경을, `ENV=dev`는 ROS가 없는 C++·Python 환경을 선택합니다. 기본 ROS 배포판은 Humble이며 새 ROS 2 프로젝트에는 Jazzy를 사용할 수 있습니다.
3. 호스트의 저장소 루트에서 개발 컨테이너를 빌드하고 엽니다.

   ```bash
   make setup
   make build
   make start
   make shell
   ```

   `make setup`은 `.env.example`을 바탕으로 로컬 `.env`를 만들고 IDE 연결을 준비합니다. 개인 설정은 Git에서 제외되는 `.env`에 둡니다. 이 파일이 이미 있으면 기존 값을 보존합니다.

4. 컨테이너 셸에서 의존성을 설치하고 프로젝트를 빌드합니다.

   ```bash
   mksync
   python3 src/example/starter_node.py
   ```

   `mksync`는 `install/.venv`를 만들고 프로젝트에 맞는 빌드를 실행합니다. 스타터 예제는 ROS 2 환경에서 노드를 초기화하고, `ENV=dev`에서는 Python 버전을 출력합니다. 팀과 CI에서 같은 의존성을 설치하려면 갱신된 `src/uv.lock`을 커밋합니다.

## 개발과 배포 구조

```mermaid
flowchart LR
    Source["프로젝트 소스와 의존성"]
    Dev["Docker 개발 컨테이너"]
    IDE["VS Code · 테스트 · 디버깅"]
    Prod["프로덕션 이미지"]
    OCI["OCI 아카이브"]
    SIF["Apptainer SIF"]
    Run["로컬 Apptainer · Slurm"]

    Source -->|"make build · make start"| Dev
    Dev --> IDE
    Source -->|"make bake-prod"| Prod
    Prod -->|"BAKE_FORMAT=oci"| OCI
    Prod --> SIF
    OCI -->|"Linux에서 변환"| SIF
    SIF --> Run
```

| 경로 | 역할 |
| --- | --- |
| [`Makefile`](Makefile) · [`compose.yaml`](compose.yaml) | 개발 명령과 ROS·GPU 프로필을 선택합니다. |
| [`docker/`](docker/) | 개발 이미지와 프로덕션 런타임을 빌드합니다. |
| [`src/`](src/) | 프로젝트 소스, 스타터 예제, Python 의존성과 잠금 파일을 둡니다. |
| [`dependencies/`](dependencies/) | APT 패키지, 외부 저장소, 오버레이를 선언합니다. |
| [`config/`](config/) · [`scripts/`](scripts/) | 셸 초기화, 호스트 감지, 빌드·배포 및 검증을 담당합니다. |

## 일상 개발

| 호스트 명령 | 하는 일 |
| --- | --- |
| `make check` · `make status` | Docker·GPU 런타임과 호스트 설정을 점검하고 컨테이너 상태를 확인합니다. |
| `make shell` · `make exec CMD='python3 --version'` | 컨테이너 셸을 열거나 명령 하나를 실행합니다. |
| `make test` · `make lint` | 프로젝트 유형에 맞는 테스트와 린트를 실행합니다. |
| `make ide-config` | 현재 `ENV`와 `GPU_MODE`에 맞는 VS Code 설정을 생성합니다. 설정을 바꾼 후 다시 실행합니다. |
| `make gpus` | 호스트의 GPU와 런타임 상태를 확인합니다. |
| `make logs` · `make down` | 로그를 확인하거나 선택한 `ENV`의 컨테이너를 제거합니다. |
| `make clean` · `make clean-all` | 호스트 빌드 산출물을 정리하거나 프로젝트의 컨테이너·볼륨·아티팩트를 초기화합니다. |
| `make help` | 전체 호스트 명령을 표시합니다. |

| 컨테이너 명령 | 하는 일 |
| --- | --- |
| `mksync` | 가상환경 생성, 의존성 설치, 빌드를 이어서 실행합니다. |
| `cbuild` · `mbuild` | ROS 워크스페이스나 CMake 프로젝트를 빌드합니다. |
| `mtest` · `mlint` | ROS, CMake, Python 프로젝트에 맞는 검사 도구를 실행합니다. |
| `gpus` · `hwcheck` | 렌더러, 장치, 마운트, 도구 상태를 확인합니다. |
| `h` | 컨테이너 셸 명령을 표시합니다. |

VS Code에서 저장소를 열고 **Dev Containers: Reopen in Container**를 실행하면 현재 개발 서비스에 연결됩니다. [일상 개발과 정리](docs/DEVELOPMENT.md) · [VS Code와 GDB·debugpy](docs/DEBUGGING.md)

## ROS와 호스트 지원

| ROS 배포판 | Ubuntu | 시스템 Python | 지원 및 확인 범위 |
| --- | --- | --- | --- |
| Humble | 22.04 | 3.10 | 기본값. CI에서 개발 이미지를 빌드하고 실행했습니다. |
| Jazzy | 24.04 | 3.12 | 프로덕션 이미지와 실제 단일 노드 Slurm SIF에서 `rclpy`를 확인했습니다. |
| Lyrical | 26.04 | 3.14 | 로컬 개발·프로덕션 이미지에서 `rclpy`를 확인했습니다. |
| Rolling | 26.04 | 3.14 | 개발 배포판. 패키지 가용성은 ROS 저장소 상태에 따릅니다. |
| Kilted | 24.04 | 3.12 | 레거시. 배포판별 스냅샷 가용성을 확인합니다. |
| Iron | 22.04 | 3.10 | 레거시. 배포판별 스냅샷 가용성을 확인합니다. |
| Foxy | 20.04 | 3.8 | 레거시. 최종 APT 스냅샷의 패키지 해석을 확인했습니다. |
| Noetic (ROS 1) | 20.04 | 3.8 | 레거시. APT 키 설치와 `catkin_make`·오버레이 계약을 확인했습니다. |

| `GPU_MODE` | 선택되는 개발 프로필 |
| --- | --- |
| `auto` | NVIDIA 런타임을 사용할 수 있으면 `nvidia`, DRI나 WSL2 D3D12 장치가 있으면 `igpu`, 그 외에는 `cpu`를 선택합니다. |
| `nvidia` | NVIDIA Container Toolkit을 사용하는 프로필을 선택합니다. |
| `intel` · `amd` · `igpu` | 통합 GPU 프로필에서 DRI 또는 WSL2 장치를 전달합니다. |
| `cpu` | GPU 전달 없이 CPU 렌더링을 사용합니다. |

WSL2의 RTX 4060 Ti 환경에서 GPU 전달과 WSLg의 X11 연결을 확인했습니다. **macOS GPU 가속은 미지원**이며 Linux 컨테이너는 CPU에서 실행합니다. ARM64 Ubuntu 베이스의 빌드와 실행은 QEMU에서 확인했습니다. [장치와 GUI 진단](docs/DIAGNOSTICS.md)

## OCI와 SIF로 배포

`make bake-prod`는 설치 산출물과 런타임 의존성을 담은 프로덕션 이미지를 생성합니다. Linux 빌드 호스트에서는 Apptainer로 SIF를 빌드해 로컬에서 먼저 실행할 수 있습니다. 아래 예시는 ROS가 없는 프로젝트를 빌드합니다.

```bash
make bake-prod ENV=dev SIF_FILE="$PWD/devkit-demo.sif"
make run-sif ENV=dev SIF_MODE=prod SIF_FILE="$PWD/devkit-demo.sif" RUN_ARGS='python3 --version'
```

- **OCI** — macOS 등 Apptainer가 없는 호스트에서는 `BAKE_FORMAT=oci`로 내보냅니다. 아카이브와 체크섬·출처 파일을 Linux로 옮겨 SIF로 변환합니다. [OCI 변환과 재현 가능한 빌드](docs/DEPLOY.md)
- **Slurm** — 로그인 노드에서 `make run-sif SIF_MODE=slurm`으로 제출합니다. 계산 노드는 제출한 이미지의 SHA-256을 확인하고 실행 결과를 기록합니다. 실제 단일 노드 Jazzy SIF에서 `rclpy`와 종료 코드 0·7을 확인했습니다. 다중 노드 태스크 배치는 모의 런타임으로 검증했습니다. MPI 연동은 미지원입니다. [공유 경로와 Slurm 제출 절차](docs/SLURM.md)

## GitHub Actions

| 워크플로 | 검사 대상 |
| --- | --- |
| [`verify.yml`](.github/workflows/verify.yml) | 호스트 계약, Python 잠금 파일, Dockerfile |
| [`images.yml`](.github/workflows/images.yml) | Ubuntu·ROS 패키지, 저장소 서명 키, Dockerfile 초기 스테이지 |
| [`images-deep.yml`](.github/workflows/images-deep.yml) | ROS 개발 컨테이너, ARM64와 프로덕션 이미지, SIF 변환, 단일 노드 Slurm 실행 |
| [`project.yml`](.github/workflows/project.yml) | 파생 프로젝트의 의존성 설치, 테스트, 린트 |

로컬에서 `make verify`로 62개 계약을 실행합니다. HPC 경로만 확인하려면 `make verify CHECKS=hpc`를 실행합니다. GitHub CLI에 로그인한 호스트에서는 `make ci`로 워크플로별 상태를 확인할 수 있습니다. [CI 실행 조건과 운영 방법](docs/DEVELOPMENT.md#-ci-github-actions)

## 개발과 유지보수

- [템플릿 채택과 프로젝트 설정](docs/GETTING_STARTED.md)
- [개발 워크플로, 정리와 상류 갱신](docs/DEVELOPMENT.md)
- [Python·ROS·APT 의존성과 잠금 파일](docs/DEPENDENCIES.md)
- [템플릿 기여 안내](.github/CONTRIBUTING.md) · [에이전트 지침](.github/GEMINI.md)
