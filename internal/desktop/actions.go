// Package desktop provides UI-independent macOS controller workflows.
package desktop

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/pi-dal/sakamoto/internal/core"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/sagernet/sing-box/daemon"
)

// SelectNode preserves the watcher's manual-selection boundary for auto groups.
func SelectNode(ctx context.Context, client *sbclient.Client, groups []*daemon.Group, groupTag, tag string) error {
	plan, err := resolveSelectionPlan(groups, groupTag, tag)
	if err != nil {
		return err
	}
	for _, step := range plan {
		if err := client.SelectOutbound(ctx, step[0], step[1]); err != nil {
			return err
		}
	}
	return nil
}

// SelectGroupOutbound fetches a fresh group snapshot when the caller has none
// and selects the requested outbound via SelectNode.
func SelectGroupOutbound(ctx context.Context, client *sbclient.Client, groupTag, tag string) error {
	groups, failures := client.SubscribeGroups(ctx)
	select {
	case <-ctx.Done():
		return ctx.Err()
	case err := <-failures:
		return err
	case value, ok := <-groups:
		if !ok {
			return errors.New("group stream ended")
		}
		return SelectNode(ctx, client, value.Group, groupTag, tag)
	}
}

func snapshotHasGroupOutbound(groups []*daemon.Group, groupTag, tag string) bool {
	_, err := resolveSelectionPlan(groups, groupTag, tag)
	return err == nil
}

func resolveSelectionPlan(groups []*daemon.Group, groupTag, tag string) ([][2]string, error) {
	var selected *daemon.Group
	for _, group := range groups {
		if group.Tag == groupTag {
			selected = group
			break
		}
	}
	if selected == nil {
		return nil, fmt.Errorf("group is no longer available; refresh and try again")
	}
	found := false
	for _, item := range selected.Items {
		if item.Tag == tag {
			found = true
			break
		}
	}
	if !found {
		return nil, fmt.Errorf("node is no longer available; refresh and try again")
	}
	if selected.Selectable {
		return [][2]string{{groupTag, tag}}, nil
	}
	for _, group := range groups {
		if group.Tag != "ManualPick" || !group.Selectable {
			continue
		}
		for _, item := range group.Items {
			if item.Tag == tag {
				return [][2]string{{"ManualPick", tag}, {"MainProxy", "ManualPick"}}, nil
			}
		}
	}
	return nil, fmt.Errorf("this node is unavailable in ManualPick")
}

// ApplyMode validates the live capability and verifies the observed result.
// Optional knownModes from an active stream avoid a redundant pre-set status RPC.
func ApplyMode(ctx context.Context, client *sbclient.Client, requested string, knownModes ...string) (string, error) {
	mode, err := core.ParseRoutingMode(requested)
	if err != nil {
		return "", err
	}
	modeList := knownModes
	if len(modeList) == 0 {
		before, err := client.ClashModeStatus(ctx)
		if err != nil {
			return "", fmt.Errorf("read routing mode: %w", err)
		}
		modeList = before.ModeList
	}
	available := ""
	for _, value := range modeList {
		if strings.EqualFold(value, string(mode)) {
			available = value
		}
	}
	if available == "" {
		return "", fmt.Errorf("%s mode is unavailable; regenerate and reconnect", mode)
	}
	if err := client.SetClashMode(ctx, available); err != nil {
		return "", fmt.Errorf("set routing mode: %w", err)
	}
	after, err := client.ClashModeStatus(ctx)
	if err != nil {
		return "", fmt.Errorf("verify routing mode: %w", err)
	}
	if !strings.EqualFold(after.CurrentMode, string(mode)) {
		return "", fmt.Errorf("routing mode was not applied; refresh and try again")
	}
	return after.CurrentMode, nil
}
