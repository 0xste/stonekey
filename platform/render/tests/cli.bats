#!/usr/bin/env bats
# stonekey.sh runs the released CLI that cli-version names, and never what is in cli/ now.

setup() {
  unset STONEKEY_CLI
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"; R="$BATS_TEST_TMPDIR/repo"; mkdir -p "$R/platform/render" "$R/cli/internal/cmd"
  cp "$INFRA"/platform/render/{stonekey,stonekey-render,validate}.sh "$R/platform/render/"; echo v1.2.3 >"$R/platform/render/cli-version"
  printf 'module stonekey.xyz/cli\n\ngo 1.24\n' >"$R/cli/go.mod"
  printf 'package cmd\n\nvar Version = "unreleased"\n' >"$R/cli/internal/cmd/cmd.go"
  program released
  git -C "$R" init -q; commit; git -C "$R" -c tag.gpgsign=false tag cli/v1.2.3
  program "not released"; commit
}
program() { printf 'package main\n\nimport (\n\t"fmt"\n\t"os"\n\n\t"stonekey.xyz/cli/internal/cmd"\n)\n\nfunc main() { fmt.Println("%s", cmd.Version, os.Args[3:]); os.Exit(3) }\n' "$1" >"$R/cli/main.go"; }
commit() { git -C "$R" add -A; git -C "$R" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm x; }
call() { run "$R/platform/render/stonekey-render.sh" a/.stonekey/b; echo "$output"; }

@test "cli: the released version runs, with its arguments and exit code, and is built once" {
  call; [ "$status" -eq 3 ]; [ "$output" = "released v1.2.3 [render a/.stonekey/b]" ]
  run "$R/platform/render/validate.sh" a/.stonekey/b; [ "$output" = "released v1.2.3 [check a/.stonekey/b]" ]
  git -C "$R" tag -d cli/v1.2.3 >/dev/null
  call; [ "$status" -eq 3 ]; [ "$output" = "released v1.2.3 [render a/.stonekey/b]" ]
  [ "$(ls "$R/build/cli")" = stonekey-v1.2.3 ]
}

@test "cli: a tag that only the origin has is fetched, as on GitHub" {
  git clone -q --depth 1 --no-tags "file://$R" "$BATS_TEST_TMPDIR/there"; R="$BATS_TEST_TMPDIR/there"
  call; [ "$output" = "released v1.2.3 [render a/.stonekey/b]" ]
}

@test "cli: no such version, or one that isn't a version, is refused" {
  echo v9.9.9 >"$R/platform/render/cli-version"; call; [ "$status" -eq 1 ]; [[ "$output" == *"no tag cli/v9.9.9"* ]] || false
  echo ../../x >"$R/platform/render/cli-version"; call; [ "$status" -eq 1 ]; [[ "$output" == *"must be like v0.1.0"* ]] || false
  [ -z "$(ls "$R/build/cli" 2>/dev/null)" ]
}

@test "cli: a version that can't be built says why" {
  echo nonsense >"$R/cli/main.go"; commit; git -C "$R" -c tag.gpgsign=false tag cli/v1.2.4; echo v1.2.4 >"$R/platform/render/cli-version"
  call; [ "$status" -eq 1 ]; [[ "$output" == *"expected 'package'"*"can't build the CLI v1.2.4"* ]] || false
}

@test "cli: another program can take its place" {
  printf '#!/bin/sh\necho mine "$3"\n' >"$BATS_TEST_TMPDIR/mine"; chmod +x "$BATS_TEST_TMPDIR/mine"
  STONEKEY_CLI="$BATS_TEST_TMPDIR/mine" call; [ "$output" = "mine render" ]
}
