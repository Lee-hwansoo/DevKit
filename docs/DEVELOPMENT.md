# 📘 DevKit 개발자 워크플로우 & 툴체인 가이드

매일 쓰는 것들입니다 — 규칙이 한 곳에서만 정의되는 구조, `mksync` 와 품질 루프, 셸 환경, 정리,
템플릿 버전과 상류 갱신, CI. 처음 프로젝트를 만드는 순서는 [GETTING_STARTED.md](GETTING_STARTED.md),
의존성 파일은 [DEPENDENCIES.md](DEPENDENCIES.md), 배포물은 [DEPLOY.md](DEPLOY.md) 가 소유합니다.
문서 전체 지도는 [README](../README.md#개발과-유지보수) 에 있습니다.

---

## 🏛️ 아키텍처: 단일 진실 공급원 (SSOT)

컨테이너 안의 모든 경로는 `${WORKSPACE_PATH}`(기본 `/workspace`) 아래에서 `config/util_paths.sh` 가
한 번 조합합니다. 호스트에서 실행되는 스크립트도 같은 파일을 소스하는데, make 가 컨테이너 경로를
호스트 레시피에도 export 하므로 `WORKSPACE_PATH` 는 **그 자리에 DevKit 트리가 있을 때만** 믿고,
아니면 자기 파일 위치로 루트를 잡습니다. 그래서 `make bake-prod` 가 `/workspace/scripts` 를 찾다 죽는 일이 없습니다.

### 📚 공유 라이브러리 — 규칙이 한 번만 정의되는 곳
이 목록은 **파생 프로젝트가 쓰라고 제공하는 API**입니다 — 인트리 호출자가 없는 심볼도
기능이며, check [provided-api]가 경로 집합과 로그 동사를 실행으로 검증합니다.
새 로직을 추가할 때는 아래 파일 중 해당 규칙의 소유자를 먼저 확인하세요. 복사본이 갈라지면
호출 지점마다 다르게 동작합니다(실제로 `apptainer_run.sh`가 런타임을 못 찾고 `singularity:
command not found`로 죽은 원인이었습니다). `scripts/verify_repo.sh`가 이 목록과 실제 파일
집합의 일치를 검사합니다.

| 파일 | 단일 정의 대상 |
| --- | --- |
| `config/util_paths.sh` | 워크스페이스 경로 전체(`WS_ROOT`·`WS_SRC`·`WS_CONFIG`·`WS_SCRIPTS`·`WS_DEPS`·`WS_BUILD`·`WS_INSTALL`·`WS_LOGS`·`WS_VENV`·`WS_VENV_PY`), `.env` 값 읽기(`devkit_env_value`), `devkit_require`, 로그 스텁 |
| `scripts/util_logging.sh` | 로그 동사(`log_ok`/`log_warn`/`log_detail`…), 배너·섹션, 스트림별 색상 판정 |
| `scripts/util_sif_common.sh` | SIF 런타임 바이너리, 아키텍처 태그, 아티팩트 이름, 엔트리포인트 경유, 런타임 환경 전달·GPU 플래그·데이터 바인드·실행 기록 |
| `scripts/util_gpu_detect.sh` | GPU 벤더·디바이스 노드 감지 |
| `scripts/util_apt_helper.sh` | 빌드 타임 APT 저장소 신뢰 앵커, 태그 필터 설치, 부트스트랩 도구 정리 |
| `scripts/util_cuda_apt.sh` | CUDA/cuDNN apt 프로파일 설치 |
| `scripts/util_setup_links.sh` | 워크스페이스 심볼릭 링크(`colcon.meta`, `.venv`, `compile_commands.json`) |
| `scripts/util_release_metadata.sh` | 릴리스 메타데이터 및 APT/pip 매니페스트 생성 |

---

## 🏁 통합 개발 워크플로우

### 1. 원클릭 가상환경 & 빌드 동기화 (`mksync`)

```bash
mksync
```

> [!TIP]
> **`mksync` 동작 시퀀스**:
> `mkenv` (venv 생성) ➔ `uvs` (`pyproject.toml` 파이썬 동기화) ➔ `sync_deps --rosdep` (vcs import + overlay + rosdep) ➔ **프로젝트 타입 판별 후 빌드**.
> - venv 는 `install/.venv` 에 만들어지고 **프로젝트 이름으로 명명**됩니다(`--prompt "$COMPOSE_PROJECT_NAME"`) —
>   프롬프트에 `(myproject-lee)` 로 보이므로 여러 워크스페이스를 오갈 때 어느 셸인지 한눈에 구분됩니다.
> - `uv sync` 는 venv 가 이미 가진 인터프리터에 고정됩니다(`--python`). 이게 없으면 uv 가 `UV_PYTHON` 과
>   불일치를 이유로 환경을 **재생성**해, ROS 이미지의 shared venv 가 pure 로 바뀌며 `rclpy`/`rospy` 가 사라집니다.
> - **프로젝트 타입 판별**: `ROS_DISTRO`가 있으면 `src/thirdparty`를 제외한 `src/`에서 `package.xml`을 찾아 **ROS**(`cbuild`)로 판별합니다. 없으면 저장소 루트 또는 `src/`의 `CMakeLists.txt`로 **CPP**(`mbuild`; 같은 `__cmake_entry`가 빌드 진입점을 정합니다), 둘 다 없으면 **PYTHON**(빌드 생략)입니다.
> - **shared venv**: `/opt/ros/<distro>`가 있으면 `--share` 없이도 `--system-site-packages` venv 가 됩니다 — ROS 파이썬 바인딩은 시스템 dist-packages에 있어 격리된 venv 에서는 import 되지 않기 때문입니다. `--share` 를 명시하는 것은 비-ROS 이미지에서 시스템 패키지를 공유하고 싶을 때만 의미가 있습니다.
> - 이미 격리된 venv 가 있는데 shared 가 필요하면 `mksync`가 조용히 진행하지 않고 `mkenv --share`를 한 번 실행하라고 멈춥니다.
> - **추가 인자 전달**: `--share`를 제외한 나머지 인자는 그대로 `uv sync`로 전달됩니다 (예: `mksync --extra gpu` — `pyproject.toml` 이 그 extra 를 선언한 뒤에).
> - `cbuild` / `mbuild` / `mksync` / `mkenv`는 모두 **함수**로 정의되어 있어 `docker build`의 비대화형 셸에서도 호출됩니다
>   (별칭은 비대화형 셸에서 전개되지 않으므로 빌드 진입점은 별칭으로 만들지 마세요 — `make verify` [build-entrypoints]이 이를 강제합니다).

의존성 파일(`pyproject.toml`, `dependencies/*`)의 규칙과 동기화 실패 정책은 [DEPENDENCIES.md](DEPENDENCIES.md) 에 있습니다.

### 2. 품질 루프 — 테스트와 린트 (`mtest` / `mlint`)

빌드(`cbuild`/`mbuild`)의 형제입니다. 둘 다 `mksync`와 **같은 프로젝트 형태 감지**를 사용하므로
플래그를 외울 필요가 없습니다.

```bash
# 컨테이너 내부
mtest                # ROS → colcon test + test-result / CMake → ctest / 순수 Python → pytest
mlint                # ruff check + ruff format --check (+ clang-format이 있으면 C/C++까지)
mlint --fix          # 자동 수정 가능한 것만 적용

# 호스트에서 (동일 경로를 make exec으로 경유)
make test ENV=ros
make lint ENV=ros FIX=1
```

**러너는 어디서 오는가**: `src/pyproject.toml`의 `[dependency-groups] dev`에 `ruff`와 `pytest`가
있고, `uv sync`는 이 그룹을 **기본으로 설치**합니다 — 즉 `mksync` 한 번이면 준비됩니다. 버전은
DevKit이 추측하지 않고 파생 프로젝트의 `uv.lock`이 고정합니다. 프로덕션 빌드는
`--no-default-groups`로 이 그룹을 제외하므로 배포 이미지에는 들어가지 않습니다
(`scripts/verify_repo.sh` check [reproducibility]가 실행으로 검증).

**규칙의 출처는 `.editorconfig` 하나**입니다. ruff와 clang-format은 `.editorconfig`를 읽지
않으므로 같은 값을 `src/pyproject.toml`의 `[tool.ruff]`와 `.clang-format`에 복제해 두었고,
셋이 어긋나면 check [style-config]가 실패합니다. 저장 시 포맷(`editor.formatOnSave`)이 적용하는
규칙과 `mlint`가 검사하는 규칙이 동일하므로, 에디터에서 깨끗한 파일은 CI에서도 깨끗합니다.

> [!NOTE]
> `clang-format`은 **선택 설치**입니다(libllvm 을 끌어와 이미지가 230 MB 늘어납니다). 에디터는
> C/C++ 확장에 내장된 복사본을 쓰지만, **CLI 는 다릅니다**: C/C++ 소스가 있는데 `clang-format`
> 이 없으면 `mlint` 는 "clean" 이 아니라 **실패**합니다 — 스타일 게이트가 장식이 되지 않도록
> 닫아 둔 것입니다. 켜려면 `dependencies/apt.txt` 의 `clang-format # dev` 주석을 풀고
> `make build` ([opt-in 되살리기](DEPENDENCIES.md#-opt-in-기능-되살리기)), 검사 없이 넘기려면
> `DEVKIT_SKIP_CLANG_FORMAT=1 make lint` 입니다(이 저장소의 `project.yml` 이 그 예입니다).
> 테스트가 아직 없는 프로젝트에서 `mtest`는 실패가 아니라 안내를 출력합니다.

CI 에서 같은 루프를 도는 `project.yml` 은 아래 [CI 절](#-ci-github-actions) 에 있습니다.

### 3. 셸 환경의 단일 정의 (One Environment, Every Shell)

`config/init_bash.sh` **한 파일**이 DevKit 셸 환경을 정의하고, bash의 세 가지 호출 방식이 모두 이를 경유합니다:

| 호출 방식 | bash가 읽는 파일 | 경로 |
| :--- | :--- | :--- |
| 로그인 | `/etc/profile` | → `profile.d/devkit-*.sh`(엔트리포인트가 남긴 값) + `BASH_ENV` 훅 → `init_bash.sh` |
| 대화형 (`make shell`) | `/etc/bash.bashrc` | → 동일 훅 |
| **비대화형** (`bash -c`, CI) | **`$BASH_ENV`** | → 동일 훅 |

- **파일 상단**(환경)은 터미널 없이도 안전해야 하므로 출력이 없습니다. **하단**(프롬프트·MOTD·완성·심볼릭 링크)은
  `case $- in *i*)` 가드 아래에 있어 스크립트 셸에서는 실행되지 않습니다.
- `__DEVKIT_ENV_READY` 마커로 멱등 처리되어, 중첩 셸은 ROS/venv를 다시 소싱하지 않습니다 (오버헤드 약 10ms).
- `~/.bashrc`에는 **스냅샷을 굽지 않고** 훅을 가리키는 한 줄만 넣습니다 — 파일을 고치면 즉시 반영됩니다.
- 엔트리포인트는 부팅 때 확정한 값(XDG 런타임 디렉터리, GPU 환경, DDS 설정)을 `/etc/profile.d/devkit-*.sh` 에 남기고,
  root 로 만든 볼륨과 첫 실행 동기화 결과의 소유권을 컨테이너 사용자에게 넘긴 뒤 권한을 낮춰 명령을 실행합니다.

#### 셸에 의존하지 않는 경로 (`/entrypoint.sh --env`)

위 훅들은 **bash 전용**입니다. `sh -c`, 바이너리 직접 exec, compose `command:`, k8s probe, VS Code 태스크 러너는
어떤 rc 파일도 거치지 않으므로 훅만으로는 원리적으로 덮을 수 없습니다.

그래서 엔트리포인트에 **exec 래퍼 모드**를 둡니다 — 부팅 때 확정된 환경을 불러온 뒤 대상을 그대로 `exec` 하므로,
셸을 전혀 거치지 않는 프로세스도 동일한 환경을 갖습니다:

```bash
docker exec <container> /entrypoint.sh --env python3 train.py
docker exec <container> /entrypoint.sh --env ./install/bin/app
docker exec <container> /entrypoint.sh --env sh -c 'echo $VIRTUAL_ENV'
```

`make exec`가 이 경로를 사용하며(구버전 이미지에서는 bash로 폴백), `make verify` [env-bridge]이 엔트리포인트를
실제로 부팅해 검증합니다.

> [!TIP]
> 호스트에서는 그냥 **`make exec`** 를 쓰면 됩니다:
>
> ```bash
> make exec CMD='python3 -m pytest'        # 언어·프레임워크 무관
> make exec CMD='cmake --build build'
> make exec CMD='ros2 topic list'          # ROS 이미지에서만 의미 있음
> ```
>
> `exec`는 `ENV=ros`/`ENV=dev` 어느 이미지에서도 동일하게 동작합니다 — 컨테이너 셸에 명령을 넘길 뿐,
> ROS를 전제하지 않습니다. `CMD` 안의 `$`는 make가 먼저 먹으므로 **두 번** 써야 컨테이너 셸에 도달합니다
> (`make exec CMD='echo $$ROS_DISTRO'`). 작은따옴표로 감싸고 중첩 큰따옴표는 피하세요 — 복잡한 인용이 필요하면
> 스크립트 파일로 만들어 `make exec CMD='bash scripts/my_task.sh'` 형태로 호출하는 편이 안전합니다.

### 4. 환경 소싱과 이동

- **`s`**: 빌드 후 또는 새 터미널에서 워크스페이스 오버레이를 소싱합니다 — ROS 2 는 `install/setup.bash`, ROS 1 은 `devel/setup.bash` 를 고릅니다. 실패한 `setup.bash` 는 성공으로 보고되지 않습니다.
- **`activate`**: `install/.venv` 진입. 새 셸은 `init_bash.sh` 가 이미 활성화해 두므로 보통 필요 없습니다.
- **`cw` / `cs` / `cc`**: 워크스페이스 루트 / `src/` / `config/`.
- **`gpu <mode>`**: 가속 모드 전환(현재 셸에 적용되고 `~/.gpu_env.sh` 에 남음). 진단은 [DIAGNOSTICS.md](DIAGNOSTICS.md).

---

## 🔁 컨테이너와 `.env` 가 어긋날 때

컨테이너는 **시작 시점의** `.env` 값을 그대로 들고 있습니다. `GPU_MODE`·`ROS_DOMAIN_ID`·`UV_EXTRA` 를
고쳐도 이미 도는 컨테이너에는 반영되지 않고, `make status` 는 새 값을 보여 줍니다. 다시 만들어야 합니다.

```bash
make restart          # stop → start (같은 ENV)
make status           # GPU Mode 줄이 실제 서비스와 일치하는지 확인
```

한 ENV 에는 컨테이너가 하나만 존재합니다 — `make start` 는 같은 ENV 의 다른 GPU 변종이 떠 있으면
먼저 제거합니다. 그래야 `make exec`·`shell`·`test`·`lint` 가 어느 것에 붙을지 모호해지지 않습니다.

## 🧹 정리와 초기화 (Cleanup)

| 명령 | 범위 | 비고 |
| :--- | :--- | :--- |
| `mclean` (컨테이너) | `build/`, `devel/`, `log/`, `install/` 의 산출물을 **비움** (마운트 지점이라 지우지는 않음) | venv 는 `mclean --all` 에서만. 남은 항목이 있으면 실패로 보고 |
| `make clean` | 호스트의 `build/`, `devel/`, `log/`, `install/` 산출물과 편의 심볼릭 링크(`compile_commands.json`, `.venv`, `colcon.meta`) | 컨테이너가 떠 있고 이 경로들이 bind 마운트면 거부 — 살아 있는 컨테이너의 마운트 지점입니다. `install/.venv` 보존 — 재생성에 `mksync` 전체가 필요. 지우려면 `KEEP_VENV=0`(확인 프롬프트). Docker 가 root 로 만든 디렉터리는 해결 명령을 안내 |
| `make clean-cache` | `.docker_cache/`(호스트 감지 캐시·플레이스홀더) | 컨테이너가 떠 있으면 거부 — Docker 가 마운트 소스를 root 로 다시 만들기 때문 |
| `make clean-all` | **ENV 양쪽 모두** — ros·dev 컨테이너 · 여섯 개 named 볼륨 · **compose 가 빌드한 이 프로젝트 이미지**(`--rmi local`) · 호스트 산출물 · 캐시 · 구운 SIF/OCI 아티팩트 | 확인 프롬프트. `KEEP_VENV=1` 은 venv 가 든 `install` 볼륨만 남겨 재빌드 후 `mksync` 없이 접속 |
| `make stop` / `make down` | 선택한 `ENV` 의 서비스만 | `ENV=ros` 는 `basic-*` 컨테이너를 건드리지 않음 |
| `make docker-clean` | **호스트 전체**의 고아 이미지 · BuildKit 캐시 · 미사용 볼륨 | 다른 프로젝트도 영향. 삭제 대상을 보여주고 확인 |

기본 구성에서 `build/install/log` 는 **named 볼륨**이므로 컨테이너 쪽 산출물은 `make clean-all` 이 제거합니다.
파괴적 타겟의 확인 생략은 `FORCE=1` 또는 `CI=true` 같은 **정확한 true 값**만 인정합니다(`FORCE=0` 은 거부).

---

## 🧬 템플릿 버전과 상류 갱신 가져오기 (Template Lifecycle)

DevKit은 템플릿이므로, 이 위에 올린 프로젝트는 **어느 리비전에서 시작했는지**와 **그 뒤 무엇이
움직였는지**를 알아야 합니다. 어떤 파일이 누구의 것인지는 [GETTING_STARTED.md](GETTING_STARTED.md#누가-무엇을-소유하나) 의 표에 있습니다.

| 파일 | 역할 |
| --- | --- |
| `VERSION` | 템플릿 리비전 한 줄. **커밋되어 파일과 함께 이동**하므로 GitHub 템플릿 버튼으로 만든(=DevKit 히스토리가 없는) 프로젝트도 자기 출발점을 압니다 |
| `v*` 주석 태그 | **무엇이 바뀌었는지**의 출처. 별도 변경 기록 파일은 두지 않습니다 — git 이 이미 가진 정보의 사본이 되고, 손으로 동기화할 두 번째 진실이 되기 때문입니다 |

### 버전 규약

버전의 "공개 API"는 **광고된 표면**입니다 — `make` 타겟, 컨테이너 내부 숏컷, `.env` 노브,
그리고 `make verify`가 검증하는 계약.

| 상승 | 파생 프로젝트에 주는 의미 |
| --- | --- |
| **MAJOR** | 계속 쓰려면 **무언가 고쳐야 함** (타겟 이름 변경, 노브 제거, 필수 파일 추가, 기본 설치에서 opt-in 으로 전환) |
| **MINOR** | 새 기능. 의존하던 것은 그대로 |
| **PATCH** | 수정만 |

### 버전 올리기

전용 도구는 없습니다. 한 줄을 고치고 태그를 붙이는 일이라, 감싸는 스크립트는 규약을 한 번 더
적어두는 것 이상을 하지 못합니다. 주석 태그의 메시지가 변경 기록입니다 — GitHub 릴리스나 별도
파일은 두지 않습니다(템플릿은 저장소 자체로 배포되고, 태그만 push 해도 Tags 페이지가 같은 것을 보여 줍니다).

| 태그 메시지 | 내용 |
| --- | --- |
| 첫 줄 | `vX.Y.Z: <한 줄 요약>` — GitHub Tags 목록에 제목으로 보이므로 짧게 |
| 본문 첫 단락 | 파생 프로젝트가 **무엇을 고쳐야 하는지**. 없으면 그렇다고 적습니다 — 파생 프로젝트가 가장 먼저 읽는 곳입니다 |
| 본문 나머지 | `git log --oneline <이전 태그>..HEAD` |

```bash
printf '%s\n' "$NEW" > VERSION                     # semver 한 줄
make verify                                         # 형식과 일관성 확인
git commit -am "chore(release): v${NEW}"
git tag -a "v${NEW}" -m "v${NEW}: <한 줄 요약>" \
    -m "Nothing for a derived project to change." \
    -m "$(git log --oneline <이전 태그>..HEAD)"
git push origin "v${NEW}"

git log  --oneline <이전 태그>..<새 태그>            # 두 버전 사이 무엇이 바뀌었나
git diff <이전 태그>..<새 태그> -- Makefile config/ scripts/ docker/   # 커널 파일만
```

### 같은 버전의 내용인지 확인하는 법

`VERSION`은 템플릿 버전이 적히는 **유일한 곳**이고 나머지는 전부 파생됩니다 — `make status`는
파일을 읽고, 릴리스 매니페스트의 `devkit_version`은 빌드 시점에 박힙니다. 그래서 조각들이
어긋날 수가 없으며, check [template-version]이 그 구조를 검사합니다(`VERSION` 밖에 버전
문자열이 하드코딩되면 실패).

```bash
make status                                                  # DevKit Version: <VERSION> (커밋)
cat /etc/devkit/devkit-release.json | grep devkit_version    # 배포된 SIF/이미지가 스스로 답함
```

매니페스트의 `git_commit`은 프로젝트 커밋, `devkit_version`은 템플릿 리비전입니다 — fork
이후 두 값은 갈라지고, "환경이 왜 달라졌나"에 답하는 쪽은 후자입니다.

- `src/pyproject.toml`의 `version`은 **당신 프로젝트의 버전**입니다. 템플릿 버전과 묶지 않으니
  자유롭게 올리세요.
- `.env`가 현재 템플릿과 같은 세대인지는 `make check`가 답합니다 — `.env.example`에 있고
  `.env`에 없는 키를 나열하므로 오래된 `.env`는 바로 드러납니다.

### 상류 갱신 가져오기

```bash
# 1) 최초 1회: 상류를 원격으로 등록
git remote add upstream https://github.com/Lee-hwansoo/DevKit.git
git fetch upstream --tags   # 태그까지: 2) 의 비교가 v* 태그를 로컬에서 찾습니다

# 2) 무엇이 바뀌었는지 먼저 읽기 (MAJOR 인지 확인)
git diff HEAD upstream/main -- VERSION
git log --oneline "v$(cat VERSION)"..upstream/main

# 3) 커널 파일만 선별 병합 — src/ 와 .env 는 당신 것이므로 건드리지 않습니다
git diff HEAD upstream/main -- Makefile config/ scripts/ docker/ compose.yaml
# 키트 소유 파일은 묶어서 갱신합니다. `scripts/verify/`의 검사가 Makefile·docker/·apt 목록·워크플로의
# 계약이기도 해서, 일부만 가져오면 4 단계의 `make verify` 가 가져오지 않은 파일을 가리키며 실패합니다.
git checkout upstream/main -- Makefile config/ scripts/ docker/ compose.yaml VERSION \
    .github/workflows/verify.yml .github/workflows/images.yml .github/workflows/images-deep.yml .github/actions/ \
    .editorconfig .clang-format .gitattributes .dockerignore

# 이전 템플릿에서 Compose 파일을 직접 참조했다면 compose.yaml로 바꿉니다.
# WSL만 점검하려면 bash scripts/check_preflight.sh --wsl을 실행합니다.
git rm --ignore-unmatch docker-compose.common.yml docker-compose.dev.yml scripts/check_wsl.sh

# 3b) 둘 다 항목을 더하는 파일은 손으로 병합합니다 (소유 표의 세 번째 부류) —
#     통째로 가져오면 당신 패키지가, 통째로 두면 키트의 새 노브가 사라집니다.
#     `make verify` 의 실패 메시지가 무엇을 더해야 하는지 그대로 알려줍니다.
git diff HEAD upstream/main -- .env.example dependencies/apt.txt dependencies/apt_ros.txt \
    .gitignore docs/ .vscode/ .devcontainer/

#     ⚠ 정체성은 가져오지 마세요. .env.example 의 COMPOSE_PROJECT_NAME 과
#     src/pyproject.toml 의 [project] name 은 이 프로젝트의 이름입니다. 상류 값(myproject)이
#     섞여 들어와도 당신의 .env 가 이기므로 당장은 아무 일도 없지만, .env 없이 클론한
#     팀원은 다른 도커 프로젝트를 상대하게 되어 컨테이너와 볼륨(빌드된 venv 포함)이
#     고아가 됩니다. 섞였다면 손으로 고치지 말고 이름의 주인에게 시키세요:
make adopt NAME=<이 프로젝트 이름>   # .env · .env.example · pyproject · uv.lock 을 한 번에

#     src/pyproject.toml 과 src/uv.lock 의 짝이 어긋난 경우는 `make verify` 가 잡습니다
#     (`uv sync --locked` 가 프로덕션 빌드에서 거부하기 전에). 이름만 어긋난 경우는
#     유효한 이름이라 계약이 잡지 못합니다 — 위 한 줄이 그 자리입니다.

# 4) 계약으로 검증한 뒤 커밋
#    3b 에서 .devcontainer/devcontainer.json 을 상류 값으로 받았다면 `make ide-config` 를
#    한 번 — service/remoteUser 는 이 호스트의 GPU 프로파일에서 나오는 값입니다.
make verify && make build && make test
```

### 통짜로 가져오기 (목록을 관리하고 싶지 않다면)

3) 의 목록은 키트가 파일을 추가할 때마다 사람이 갱신해야 하고, 빠뜨리면 옛 파일이 조용히 남습니다.
반대로 **전부 가져온 뒤 당신 것만 되돌리는** 방법도 있습니다 — 관리할 목록이 "포크가 소유하는 것"
쪽으로 바뀌는데, 그쪽이 더 작고 잘 변하지 않습니다.

```bash
git status --porcelain   # 반드시 깨끗한 트리에서 (되돌릴 것이 섞이면 구분할 수 없습니다)

git checkout upstream/main -- .          # 상류의 모든 파일 — 당신 것도 함께 덮입니다
git rm --ignore-unmatch docker-compose.common.yml docker-compose.dev.yml scripts/check_wsl.sh
git checkout HEAD -- src README.md LICENSE .github/workflows/project.yml \
    dependencies/dependencies.repos dependencies/overlay   # 되돌리기: 소유 표의 왼쪽 열
git checkout HEAD -- .env.example dependencies/apt.txt dependencies/apt_ros.txt \
    .gitignore .vscode .devcontainer     # 세 번째 부류: 내 값을 되찾습니다 (VERSION 은 되돌리지 않습니다)
make adopt NAME=<이 프로젝트 이름>        # 정체성을 다시 씌우고
make setup && make verify                 # 호스트 값(.env·IDE)을 다시 만든 뒤 계약 검증

# 세 번째 부류에 상류가 더한 것 — 되돌렸으니 여기서 골라 넣습니다
git diff HEAD upstream/main -- .env.example dependencies/apt.txt dependencies/apt_ros.txt \
    .gitignore .vscode .devcontainer
```

> [!WARNING]
> 되돌리기 줄을 빠뜨리면 `src/`·`README.md`·`dependencies/` 가 상류 것으로 바뀝니다.
> 반대로 `VERSION` 은 **되돌리지 않습니다** — 키트 소유이고, 이 체크아웃이 지금 서 있는 리비전을
> 가리켜야 `make status` 와 릴리스 매니페스트의 `devkit_version`, 그리고 2) 의 버전 비교가 맞습니다.
> `git checkout upstream/main -- .` 은 **상류에 존재하는 모든 경로**를 덮어쓰므로,
> 당신만 가진 디렉터리(예: `src/my_package/`)는 남지만 이름이 겹치는 파일은 사라집니다.
> 깨끗한 트리에서 시작하면 `git diff` 로 무엇이 바뀌었는지 그대로 검토할 수 있습니다.

> [!TIP]
> `make verify`가 통과하면 병합이 키트의 런타임 계약을 깨지 않았다는 뜻입니다. 반대로 실패
> 메시지는 어느 계약이 깨졌는지 슬러그로 알려주므로(`check [env-bridge]` 등), 그 항목만
> 확인하면 됩니다. `.env`는 절대 상류에서 덮어쓰지 말고 `.env.example`과 **차이만** 보세요:
> `diff <(sort .env.example) <(sort .env) | head -40`

---

## 📄 라이선스 및 사용 지침 (License & Usage)

본 **DevKit** 보일러플레이트 코드 및 설정 파일은 **[MIT-0 (MIT No Attribution)](../LICENSE)** 라이선스로 제공됩니다.

- **출처 표기 의무 없음**: 템플릿 사용 시 원작자나 출처를 명시할 필요가 없으며, 상용·개인·기업 내부망 등 어떤 목적이든 자유롭게 활용 가능합니다.
- **자유로운 라이선스 변경**: 새 프로젝트에 이 템플릿을 사용할 때 루트의 `LICENSE` 파일을 자유롭게 삭제하거나 본인 프로젝트의 라이선스로 덮어쓸 수 있습니다.

---

## 🤖 CI (GitHub Actions)

| 워크플로 | 실행 조건 | 검증 범위 |
| :--- | :--- | :--- |
| `verify.yml` | 모든 push·PR, 수동 | Ubuntu와 macOS에서 계약 검증. Ubuntu에서 컨테이너와 동일한 버전의 `uv lock --check`, Dockerfile 검사, 파생 프로젝트 채택을 검증합니다. |
| `images.yml` | Dockerfile, 설정, 스크립트, APT 매니페스트 변경, 월요일 03:00 UTC, 수동 | ROS·CUDA 저장소, APT 후보 패키지, Dockerfile 초기 스테이지를 검사합니다. 필요한 저장소에 닿지 못한 경우 해당 단계는 실패합니다. |
| `images-deep.yml` | 이미지·배포 입력이 바뀐 PR, 월요일 04:00 UTC, 수동 | 전체 ROS 개발 이미지, ARM64 프로덕션 이미지, dev·ROS SIF, 실제 SLURM 단일 노드 실행을 검사합니다. |
| `project.yml` | `src/**`, `dependencies/**`, `.env.example`, 루트 CMake 파일, 워크플로 변경, 수동 | 프로젝트의 개발 이미지를 띄우고 `mksync --locked`, 린트, 테스트를 실행합니다. |

같은 ref에서 새 실행이 시작되면 이전 실행을 취소합니다. WSL2 전용 장치와 WSLg 검증 결과는 README의 참조 호스트 기록을 확인합니다.
`main`의 브랜치 규칙에는 모든 PR에서 생성되는 `contracts + Dockerfile lint`와 `macOS host (BSD sed/awk/stat)`를 필수 검사로 지정할 수 있습니다. 이미지·배포 관련 PR은 `images-deep` 결과도 확인한 후 병합합니다.

**켜고 끄기** — 코드를 고치지 않습니다. 켜짐·꺼짐의 진실은 GitHub 에 있고(`gh workflow list`), DevKit 은 그것을
읽고 쓰는 스위치만 제공합니다 — `.env` 에 값을 두면 GitHub 이 읽지 못하는 사본이 되어 어긋날 뿐이라 두지 않습니다.
파일을 지우는 것도 권하지 않습니다: 상류 갱신 때 되살아납니다.

| 범위 | 끄기 | 켜기 · 확인 |
| :--- | :--- | :--- |
| 저장소의 **모든 워크플로** | `make ci-off` | `make ci-on` · 상태는 `make ci`(워크플로별) 또는 `make status` 의 `GitHub CI:` 한 줄 |
| 워크플로 **하나** (push · cron · 수동 모두) | `gh workflow disable images` | `gh workflow enable images` · `gh workflow list --all` |
| 저장소 **전체 Actions** | `gh api -X PUT repos/<owner>/<repo>/actions/permissions -f enabled=false` | 같은 명령에 `true` |
| 이 **커밋 한 번**만 | 커밋 메시지에 `[skip ci]` | — |

`make ci*` 는 GitHub CLI(`gh`, 로그인 상태)가 필요합니다 — 없으면 `make check` 가 경고하고 `make ci` 는 상태를 unknown 으로 표시합니다. 끈 워크플로는
`workflow_dispatch` 도 막히므로 무거운 잡을 손으로 돌리려면 먼저 켭니다. `make verify` 의 [host-prereqs] 가 이 스위치를
스텁 `gh` 위에서 실행으로 검증합니다.

GitHub 토큰은 체크아웃 읽기 권한만 사용합니다. 이미지 잡은 공통 계약 검사를 먼저 실행합니다.
Dockerfile을 직접 빌드하는 잡은 BuildKit 레이어 캐시를 사용합니다. `make build`와 `make bake-prod`를 검사하는 잡은 개발자가 쓰는 명령을 그대로 실행합니다.

### 전체 이미지 검사

| 잡 | 검사하는 동작 |
| :--- | :--- |
| `contracts` | 이미지 잡이 시작되기 전 Ubuntu 기본 러너와 Ubuntu 24.04에서 계약을 한 번씩 실행 |
| `runtime-smoke` | 전체 ROS 이미지 빌드, 컨테이너 시작, `rclpy` 임포트, `mksync` 이후의 가상환경 |
| `arm64-image` | QEMU에서 ARM64 프로덕션 이미지 실행, 임의 UID의 가상환경 접근, 아티팩트 아키텍처 이름 |
| `sif-artifact` | Ubuntu 24.04와 Apptainer로 dev OCI 아카이브를 SIF로 변환하고 Jazzy SIF를 직접 빌드. 체크섬, OCI 출처, 종료 코드 0과 7, 실제 단일 노드 SLURM에서의 `rclpy` 임포트 |
| `prod-artifact` | dev, Humble, Jazzy, Lyrical 프로덕션 이미지의 가상환경, ROS 초기화, 런타임 매니페스트 |

수동 검증은 대상 ref를 지정해 실행합니다.

```bash
gh workflow run images-deep --ref my-branch
```

### 로컬에서 필요한 검사만 실행

`make verify`는 모든 계약을 실행합니다. 개별 작업을 점검할 때는 영역을 선택합니다.
실제 검사는 `scripts/verify/` 아래에 있습니다. 각 파일의 슬러그가 문서에 인용한 계약 이름입니다.

```bash
bash scripts/verify_repo.sh --list
make verify CHECKS=hpc
```

---

## 🧓 레거시 티어 (ROS 1)

ROS 1 noetic 은 2025 년 5 월에 EOL 이 되었습니다. DevKit 은 그 경로를 **유지하고 계약으로 검증**하지만
(`catkin_make`·`devel/` 오버레이·ROS 1 apt 키 경로·shared venv) 새 기능은 ROS 2 에만 추가합니다.
20.04 이전 배포판 이름(melodic·kinetic)은 베이스 이미지 매핑이 없어 어차피 빌드되지 않았으므로 제거했습니다 —
`ROS_DISTRO=noetic` 만 ROS 1 입니다.

## 🔁 제거된 이름 (Removed Names)

**한 동작에 이름 하나** — 옛 이름을 위임으로 남겨 두면 표면이 두 배가 되고, 무엇이 정식
이름인지 문서·탭 완성·계약이 각각 답해야 합니다. 한동안 안내와 함께 위임했던 아래 이름들은
**제거되었습니다** — 위임은 더 이상 없고, 옛 이름을 부르면 make 가 그런 타깃이 없다고 답합니다.
streamline 이전에서 갈라진 포크가 상류를 병합할 때는 자기 스크립트의 왼쪽 이름을 오른쪽으로
바꾸면 됩니다 — sed 한 줄입니다.

| 제거된 이름 | 쓸 이름 | 왜 없어졌나 |
| :--- | :--- | :--- |
| 타깃 `check-host` · `env-check` | `make check` | 호스트 점검과 `.env` 키 비교가 `check` 하나로 통합 |
| 타깃 `completion` · `completion-install` | `make setup` | `setup` 이 탭 완성을 `~/.bashrc` 에 등록 |
| 셸 함수 `hw_check` (컨테이너) | `hwcheck` | 동일 스크립트, 이름만 |
| `GPU_MODE=software` | `GPU_MODE=cpu` | `cpu` 와 완전히 같은 동작이었고 문서화된 적이 없음 |

> **`software` GPU 모드도 같은 이유로 제거되었습니다.** `cpu`와 완전히 동일한 동작이었고
> `GPU_MODE`·`gpu` 명령·README 어디에도 문서화된 적이 없는 내부 동의어였기 때문입니다.
> 한 동작에 두 이름을 남기지 않는다는 원칙에 따라 `cpu` 하나만 유지합니다.
