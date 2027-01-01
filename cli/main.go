// Command stonekey is what the platform team runs, by hand and in CI. It works on a checkout of this repository.
package main

import (
	"context"
	"os"
	"os/signal"

	"stonekey.xyz/cli/internal/cmd"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	code := cmd.Execute(ctx)
	stop()
	os.Exit(code)
}
