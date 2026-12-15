# End-to-end tests

These tests run the `stefunny` binary against [AWS Emulator](https://docs.aws.amazon.com/emulator/latest/userguide/what-is-service.html),
a local emulator of the AWS APIs. They need no AWS account and never call AWS.

`run.sh` deploys `stefunny.yaml` and checks `render`, `deploy` (create, update, dry run, trigger enable and disable),
`status`, `diff`, `execute`, `versions`, `rollback` and `delete`, including the EventBridge rule, the EventBridge Scheduler
schedule, and the `tfstate` template function reading a `terraform.tfstate` from S3.

## Run locally

1. Install AWS Emulator and the AWS CLI v2. On Linux, install the emulator package as in
   [Getting started on Linux](https://docs.aws.amazon.com/emulator/latest/userguide/getting-started-linux.html).
2. Run `task e2e`. It builds `./dist/stefunny`, starts an emulator on port 9297 (`AWS_EMULATOR_PORT` to change it),
   runs `run.sh` with the AWS CLI and SDK pointed at it, and stops the emulator.

`run.sh` refuses to run unless `AWS_ENDPOINT_URL` points to `https://127.0.0.1:<port>` and the caller identity is the
emulator's account `000000000000`.
