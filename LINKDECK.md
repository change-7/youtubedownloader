# LinkDeck 연결

`YouTubeDownloader` 스킴으로 빌드한 `VideoSimpleToolkit.app`을 LinkDeck 버튼에 등록하고 최초 API 연결을 승인하세요. 설정 → ChatGPT 연결 → 등록된 앱 API에서 확인할 수 있습니다. 연결 중 등록했다면 ChatGPT 도구 목록을 새로고침하세요. 앱 위치나 `linkdeck.json` 내용이 변경되면 다시 승인해야 합니다.

LinkDeck이 `/Applications/Video Simple Toolkit.app`을 실행하는 경우, 빌드 폴더의 새 앱을 만드는 것만으로는 설치 앱이 갱신되지 않습니다. 새 앱 번들 전체를 설치 경로에 복사해야 합니다. `Contents/Resources/linkdeck.json`과 MCP 실행 파일을 함께 교체하세요. 리소스만 추가하면 이전 실행 파일은 `--mcp`를 처리하지 못합니다.

번들의 `Contents/Resources/linkdeck.json`은 `video_toolkit` ID와 `--mcp` 인수를 지정합니다. 번들 실행 파일은 이 인수로 실행하면 GUI 없이 줄 단위 MCP JSON-RPC를 처리합니다. 일반 실행은 기존 SwiftUI 앱을 엽니다.

공개 도구:

- `start_download`: `url`, 선택 `preset` (`best_quality_mp4` 또는 `audio_only_m4a`). 앱에서 지정한 저장 폴더를 사용하며, 아직 지정하지 않았다면 사용자 다운로드 폴더를 사용합니다. `output_directory` 인수는 받지 않습니다. 작업 ID를 즉시 반환합니다.
- `get_download_status`: `job_id`로 진행 상태와 결과 경로, 오류를 조회합니다.
- `cancel_download`: `job_id`의 작업 중지를 요청합니다. 미완료 파일을 정리할 수 있습니다.

ChatGPT에는 `linkdeck_app_video_toolkit__` 접두사가 붙습니다. 한 연결에서 동시에 한 작업, 총 32개 작업을 지원합니다. 도구 목록은 한 페이지이므로 `nextCursor`가 없습니다. 작업 ID는 연결 동안만 유지되며 연결 종료 시 진행 중인 작업을 중지합니다. 완료될 때까지 연결을 유지하고 상태를 조회하세요. GUI의 다운로드 목록과는 별도 실행입니다.

먼저 앱에서 yt-dlp/ffmpeg 설치 및 경로 설정을 완료하세요. 기본 경로는 `/opt/homebrew/bin`입니다. ffprobe가 설치되어 있으면 기존 파일 검증을 재사용합니다. API는 도구 자동 설치, 인증 키 전달, 쿠키/로그인 설정을 수행하지 않습니다. 스트림 녹화는 기존 다운로드 관리자가 지원하는 URL 방식으로 처리합니다. 영상 병합과 자막 생성은 이번 API의 공개 도구에 포함하지 않습니다.

빌드된 앱의 통합 검증:

```sh
python3 Tests/linkdeck_mcp_smoke.py /path/to/VideoSimpleToolkit.app
```

테스트는 임시 가짜 yt-dlp/ffmpeg/ffprobe로 완료·검증 실패·취소를 확인하며 실제 네트워크 다운로드나 저장된 사용자 설정 변경은 수행하지 않습니다.

각 LinkDeck 작업은 저장 폴더 안의 `.linkdeck-<작업 ID>` 전용 폴더에서 실행합니다. 결과물 검증 후 저장 폴더로 옮기고 전용 폴더와 그 안의 임시 파일을 삭제합니다. 같은 이름의 기존 파일이 있으면 숫자를 붙여 보존합니다. 성공·실패·취소 모두 전용 임시 폴더를 삭제하며, 실패한 작업은 복구용 파일을 남기지 않습니다. 연결 종료 시 진행 중인 작업을 취소하고 정리를 기다린 뒤 종료합니다. 상태 조회는 정리가 끝난 뒤 종료 상태를 반환하며, 상태 조회를 하지 않아도 정리는 실행됩니다. 삭제 권한 문제로 정리에 실패하면 오류를 반환합니다. 저장 폴더에 원래 있던 파일이나 다른 프로그램이 만든 임시 폴더는 삭제하지 않습니다.

이전 도구 목록을 사용 중인 ChatGPT에서는 도구 목록을 새로고침하세요. 다운로드할 때 폴더 경로를 전달할 필요가 없습니다.
