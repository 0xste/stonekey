package deliver

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"stonekey.xyz/cli/internal/check"
	"stonekey.xyz/cli/internal/render"
)

// Render checks a service, renders it, and saves the changes as patches. Nothing is committed. Next to the patch:
//
//	<patch>.<region>  for each region of production, unless something may not go there
//	<patch>.refused   what may not go to production, and why
//	<patch>.held      what a LOCK held back elsewhere
//	<patch>.service   the service's name
func (d *Delivery) Render(ctx context.Context, service, patch string) error {
	old, err := filepath.Glob(patch + ".*")
	if err != nil {
		return err
	}
	for _, f := range append(old, patch) {
		if err := os.Remove(f); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	o := d.Options
	o.ServiceDir, o.Monorepo = service, true
	if err := check.Run(ctx, o); err != nil {
		return err
	}
	if len(o.Providers) == 0 {
		for _, c := range d.real() {
			o.Providers = append(o.Providers, c.Provider)
		}
		slices.Sort(o.Providers)
		if o.Providers = slices.Compact(o.Providers); len(o.Providers) == 0 {
			return errors.New("the inventory has no real cluster")
		}
	}
	var held, refused []string
	err = render.Run(ctx, o)
	if locks := new(render.HeldError); errors.As(err, &locks) {
		fmt.Fprintln(d.Stderr, locks)
		for _, l := range locks.Locks {
			if strings.HasPrefix(l, "production held: ") {
				refused = append(refused, l)
			} else {
				held = append(held, l)
			}
		}
	} else if err != nil {
		return err
	}
	if _, err := d.git(ctx, "add", "-A", "--", "clusters"); err != nil {
		return err
	}
	changes, err := d.changes(ctx)
	if err != nil {
		return err
	}
	production := d.production("")
	in := func(c change) bool { return matches(production, c.path) }
	if err := d.save(ctx, patch, changes, func(c change) bool { return !in(c) }); err != nil {
		return err
	}
	images, err := d.unsigned(ctx, changes)
	if err != nil {
		return err
	}
	for _, i := range images {
		if !i.production {
			fmt.Fprintf(d.Stderr, "warning: %s %s\n", i.name, i.why)
			continue
		}
		line := "production refused: " + i.name + " " + i.why
		fmt.Fprintln(d.Stderr, line)
		refused = append(refused, line)
	}
	name, err := filepath.Abs(service)
	if err != nil {
		return err
	}
	for file, lines := range map[string][]string{"held": held, "refused": refused, "service": {filepath.Base(name)}} {
		if len(lines) > 0 {
			if err := os.WriteFile(patch+"."+file, []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
				return err
			}
		}
	}
	if len(refused) > 0 {
		return nil
	}
	for _, region := range d.regions() {
		files := d.production(region)
		if err := d.save(ctx, patch+"."+region, changes, func(c change) bool { return matches(files, c.path) }); err != nil {
			return err
		}
	}
	return nil
}

// regions of production, in the order of the inventory.
func (d *Delivery) regions() []string {
	var all []string
	for _, c := range d.real() {
		if c.Env == "production" && !slices.Contains(all, c.Region) {
			all = append(all, c.Region)
		}
	}
	return all
}

// save writes the staged changes that are wanted as a patch. Without any, the file is empty.
func (d *Delivery) save(ctx context.Context, file string, changes []change, wanted func(change) bool) error {
	args := []string{"--literal-pathspecs", "diff", "--cached", "--no-renames", "--binary", "--"}
	before := len(args)
	for _, c := range changes {
		if wanted(c) {
			args = append(args, c.path)
		}
	}
	text := ""
	if len(args) > before {
		var err error
		if text, err = d.git(ctx, args...); err != nil {
			return err
		}
	}
	return os.WriteFile(file, []byte(text), 0o644)
}
