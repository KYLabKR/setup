### phase

- ph 설치

  ```bash
  curl -fsSL https://raw.githubusercontent.com/KYLabKR/setup/main/phase/index.sh | bash
  ```

- 개발, 배포 env 내려받기 (option)

  ```bash
  alias pullph='ph secrets export --env Development > .env.dev & ph secrets export --env Production > .env.prod'
  ```
