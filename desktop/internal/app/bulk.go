package app

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

const bulkContainerConcurrency = 3

// bulkOp tracks live progress of an in-flight async bulk operation.
type bulkOp struct {
	page      int
	verb      string // "Starting", "Stopping", "Restarting", "Deleting"
	total     int
	completed int
	current   string
}

func (b *bulkOp) statusLine() string {
	if b == nil || b.total <= 0 {
		return ""
	}
	step := b.completed + 1
	if step > b.total {
		step = b.total
	}
	return fmt.Sprintf("%s %d of %d…", b.verb, step, b.total)
}

func (b *bulkOp) progressPct() float64 {
	if b == nil || b.total <= 0 {
		return 0
	}
	return float64(b.completed) * 100.0 / float64(b.total)
}

type bulkItem struct {
	id    string
	label string
}

type bulkItemError struct {
	label string
	err   error
}

func (a *App) isBusy() bool {
	return a.busyAction != "" || a.bulk != nil || a.storageBusyAction != ""
}

// =============================================================================
// Containers ordering & multi-selection
// =============================================================================

type composeStackGroup struct {
	Project      string
	Containers   []dokar.ContainerRecord
	RunningCount int
	TotalCount   int
	Collapsed    bool
}

type containerListSections struct {
	Stacks            []composeStackGroup
	StandaloneRunning []dokar.ContainerRecord
	StandaloneExited  []dokar.ContainerRecord
}

func containerMatchesQuery(rec dokar.ContainerRecord, q string) bool {
	if q == "" {
		return true
	}
	hay := strings.ToLower(rec.Name + " " + rec.Image + " " + rec.ID + " " + rec.ComposeProject() + " " + rec.ComposeService() + " " + rec.HealthStatus())
	return strings.Contains(hay, q)
}

// groupFilteredContainers groups Compose containers by com.docker.compose.project
// (active stacks first, then alphabetical; services sorted running-first then by service/name)
// and separates standalone containers into Running and Stopped sections.
func (a *App) groupFilteredContainers(query string) containerListSections {
	q := strings.TrimSpace(strings.ToLower(query))
	stackMap := make(map[string]*composeStackGroup)
	var out containerListSections

	for _, rec := range a.containers {
		if !containerMatchesQuery(rec, q) {
			continue
		}
		if proj := rec.ComposeProject(); proj != "" {
			grp, ok := stackMap[proj]
			if !ok {
				grp = &composeStackGroup{
					Project:   proj,
					Collapsed: a.isStackCollapsed(proj) && q == "",
				}
				stackMap[proj] = grp
			}
			grp.Containers = append(grp.Containers, rec)
			grp.TotalCount++
			if rec.IsRunning() {
				grp.RunningCount++
			}
			continue
		}
		if rec.IsRunning() {
			out.StandaloneRunning = append(out.StandaloneRunning, rec)
		} else {
			out.StandaloneExited = append(out.StandaloneExited, rec)
		}
	}

	if len(stackMap) > 0 {
		out.Stacks = make([]composeStackGroup, 0, len(stackMap))
		for _, grp := range stackMap {
			sort.Slice(grp.Containers, func(i, j int) bool {
				ri, rj := grp.Containers[i].IsRunning(), grp.Containers[j].IsRunning()
				if ri != rj {
					return ri
				}
				si, sj := strings.ToLower(grp.Containers[i].ComposeService()), strings.ToLower(grp.Containers[j].ComposeService())
				if si != sj {
					return si < sj
				}
				ni, nj := strings.ToLower(grp.Containers[i].Name), strings.ToLower(grp.Containers[j].Name)
				if ni != nj {
					return ni < nj
				}
				return grp.Containers[i].ID < grp.Containers[j].ID
			})
			out.Stacks = append(out.Stacks, *grp)
		}
		sort.Slice(out.Stacks, func(i, j int) bool {
			ai, aj := out.Stacks[i].RunningCount > 0, out.Stacks[j].RunningCount > 0
			if ai != aj {
				return ai
			}
			pi, pj := strings.ToLower(out.Stacks[i].Project), strings.ToLower(out.Stacks[j].Project)
			if pi != pj {
				return pi < pj
			}
			return out.Stacks[i].Project < out.Stacks[j].Project
		})
	}
	return out
}

// orderedContainers returns all containers in canonical display order:
// Compose stacks (expanded) first, then standalone running, then standalone exited.
func (a *App) orderedContainers() []dokar.ContainerRecord {
	sections := a.groupFilteredContainers("")
	out := make([]dokar.ContainerRecord, 0, len(a.containers))
	for _, stack := range sections.Stacks {
		out = append(out, stack.Containers...)
	}
	out = append(out, sections.StandaloneRunning...)
	out = append(out, sections.StandaloneExited...)
	return out
}

// splitFilteredContainers splits containers into running and exited groups filtered by query.
func (a *App) splitFilteredContainers(query string) (running, exited []dokar.ContainerRecord) {
	q := strings.TrimSpace(strings.ToLower(query))
	for _, rec := range a.containers {
		if !containerMatchesQuery(rec, q) {
			continue
		}
		if rec.IsRunning() {
			running = append(running, rec)
		} else {
			exited = append(exited, rec)
		}
	}
	return running, exited
}

// visibleContainers returns currently visible (filtered) containers in exact list display order.
// Containers inside collapsed Compose stacks are omitted so keyboard stepping, Shift-range
// selection, and Cmd+A match the rows visible on screen.
func (a *App) visibleContainers() []dokar.ContainerRecord {
	sections := a.groupFilteredContainers(a.filterQuery)
	out := make([]dokar.ContainerRecord, 0, len(a.containers))
	for _, stack := range sections.Stacks {
		if stack.Collapsed {
			continue
		}
		out = append(out, stack.Containers...)
	}
	out = append(out, sections.StandaloneRunning...)
	out = append(out, sections.StandaloneExited...)
	return out
}

func (a *App) isContainerSelected(id string) bool {
	if id == "" {
		return false
	}
	if a.selectedContainerIDs != nil {
		return a.selectedContainerIDs[id]
	}
	return id == a.selectedContainerID
}

func (a *App) selectedContainerCount() int {
	if a.selectedContainerIDs != nil {
		return len(a.selectedContainerIDs)
	}
	if a.selectedContainerID != "" {
		return 1
	}
	return 0
}

func (a *App) isContainerMultiSelect() bool {
	return a.selectedContainerCount() >= 2
}


func (a *App) allVisibleContainersSelected() bool {
	visible := a.visibleContainers()
	if len(visible) == 0 {
		return false
	}
	for _, rec := range visible {
		if !a.isContainerSelected(rec.ID) {
			return false
		}
	}
	return true
}

func (a *App) selectedContainersInOrder() []dokar.ContainerRecord {
	if a.selectedContainerIDs == nil {
		if sel := a.selectedContainer(); sel != nil {
			return []dokar.ContainerRecord{*sel}
		}
		return nil
	}
	ordered := a.orderedContainers()
	out := make([]dokar.ContainerRecord, 0, len(a.selectedContainerIDs))
	for _, rec := range ordered {
		if a.selectedContainerIDs[rec.ID] {
			out = append(out, rec)
		}
	}
	return out
}

func (a *App) handleContainerRowClick(id string, mods ui.Modifiers) {
	if id == "" {
		return
	}
	a.confirmDeleteContainerID = ""
	a.containerBulkDeleteConfirm = false

	// Shift-click: contiguous range from anchor to clicked item in visible/filtered order.
	if mods&ui.Shift != 0 {
		visible := a.visibleContainers()
		anchor := a.containerAnchorID
		if anchor == "" {
			anchor = a.selectedContainerID
		}
		anchorIdx, clickIdx := -1, -1
		for i, rec := range visible {
			if rec.ID == anchor {
				anchorIdx = i
			}
			if rec.ID == id {
				clickIdx = i
			}
		}
		if clickIdx < 0 {
			return
		}
		if anchorIdx < 0 {
			anchorIdx = clickIdx
			a.containerAnchorID = id
		}
		lo, hi := anchorIdx, clickIdx
		if lo > hi {
			lo, hi = hi, lo
		}
		var next map[string]bool
		if mods&ui.Cmd != 0 {
			next = make(map[string]bool, len(a.selectedContainerIDs)+(hi-lo+1))
			for k, v := range a.selectedContainerIDs {
				if v {
					next[k] = true
				}
			}
			if len(next) == 0 && a.selectedContainerID != "" {
				next[a.selectedContainerID] = true
			}
		} else {
			next = make(map[string]bool, hi-lo+1)
		}
		for i := lo; i <= hi; i++ {
			next[visible[i].ID] = true
		}
		if a.containerAnchorID == "" {
			a.containerAnchorID = visible[anchorIdx].ID
		}
		if len(next) == 1 {
			a.selectedContainerIDs = nil
			a.selectContainer(id)
			return
		}
		a.selectedContainerIDs = next
		a.selectedContainerID = id
		return
	}

	// Cmd-click: toggle item in/out of selection set (keeping at least 1 selected item).
	if mods&ui.Cmd != 0 {
		if a.selectedContainerIDs == nil {
			if a.selectedContainerID == id {
				a.containerAnchorID = id
				return
			}
			a.selectedContainerIDs = make(map[string]bool, 2)
			if a.selectedContainerID != "" {
				a.selectedContainerIDs[a.selectedContainerID] = true
			}
		}
		if a.selectedContainerIDs[id] {
			if len(a.selectedContainerIDs) > 1 {
				delete(a.selectedContainerIDs, id)
			}
		} else {
			a.selectedContainerIDs[id] = true
			a.selectedContainerID = id
			a.containerAnchorID = id
		}
		a.syncContainerPrimaryAfterToggle()
		return
	}

	// Plain click: single selection.
	a.selectedContainerIDs = nil
	a.containerAnchorID = id
	a.selectContainer(id)
}

func (a *App) syncContainerPrimaryAfterToggle() {
	switch len(a.selectedContainerIDs) {
	case 0:
		a.selectedContainerID = ""
		a.selectedContainerIDs = nil
	case 1:
		var only string
		for k := range a.selectedContainerIDs {
			only = k
		}
		a.selectContainer(only)
		a.containerAnchorID = only
		a.selectedContainerIDs = nil
	default:
		if !a.selectedContainerIDs[a.selectedContainerID] {
			for _, rec := range a.orderedContainers() {
				if a.selectedContainerIDs[rec.ID] {
					a.selectedContainerID = rec.ID
					break
				}
			}
		}
		if !a.selectedContainerIDs[a.containerAnchorID] {
			a.containerAnchorID = a.selectedContainerID
		}
	}
}

// stepContainerSelection implements native macOS Up/Down and Shift+Up/Shift+Down list navigation.
func (a *App) stepContainerSelection(delta int, extend bool) {
	visible := a.visibleContainers()
	if len(visible) == 0 {
		return
	}
	a.confirmDeleteContainerID = ""
	a.containerBulkDeleteConfirm = false

	curIdx := -1
	for i, rec := range visible {
		if rec.ID == a.selectedContainerID {
			curIdx = i
			break
		}
	}

	var nextIdx int
	if curIdx < 0 {
		if delta > 0 {
			nextIdx = 0
		} else {
			nextIdx = len(visible) - 1
		}
	} else {
		nextIdx = curIdx + delta
		if nextIdx < 0 {
			nextIdx = 0
		} else if nextIdx >= len(visible) {
			nextIdx = len(visible) - 1
		}
	}

	nextID := visible[nextIdx].ID
	if !extend {
		a.selectedContainerIDs = nil
		a.containerAnchorID = nextID
		a.selectContainer(nextID)
		return
	}

	anchor := a.containerAnchorID
	if anchor == "" {
		anchor = a.selectedContainerID
	}
	anchorIdx := -1
	for i, rec := range visible {
		if rec.ID == anchor {
			anchorIdx = i
			break
		}
	}
	if anchorIdx < 0 {
		anchorIdx = curIdx
		if anchorIdx < 0 {
			anchorIdx = nextIdx
		}
		a.containerAnchorID = visible[anchorIdx].ID
	}

	lo, hi := anchorIdx, nextIdx
	if lo > hi {
		lo, hi = hi, lo
	}
	if lo == hi {
		a.selectedContainerIDs = nil
		a.containerAnchorID = nextID
		a.selectContainer(nextID)
		return
	}
	next := make(map[string]bool, hi-lo+1)
	for i := lo; i <= hi; i++ {
		next[visible[i].ID] = true
	}
	a.selectedContainerIDs = next
	a.selectedContainerID = nextID
}

func (a *App) selectAllVisibleContainers() {
	visible := a.visibleContainers()
	if len(visible) == 0 {
		return
	}
	a.confirmDeleteContainerID = ""
	a.containerBulkDeleteConfirm = false
	if len(visible) == 1 {
		a.selectContainer(visible[0].ID)
		a.containerAnchorID = visible[0].ID
		a.selectedContainerIDs = nil
		return
	}
	next := make(map[string]bool, len(visible))
	for _, rec := range visible {
		next[rec.ID] = true
	}
	a.selectedContainerIDs = next
	a.containerAnchorID = visible[0].ID
	if !next[a.selectedContainerID] {
		a.selectedContainerID = visible[0].ID
	}
}

func (a *App) exitContainerMultiSelect() {
	a.confirmDeleteContainerID = ""
	a.containerBulkDeleteConfirm = false
	target := a.selectedContainerID
	if target != "" {
		found := false
		for _, rec := range a.containers {
			if rec.ID == target {
				found = true
				break
			}
		}
		if !found {
			target = ""
		}
	}
	if target == "" && len(a.selectedContainerIDs) > 0 {
		for _, rec := range a.orderedContainers() {
			if a.selectedContainerIDs[rec.ID] {
				target = rec.ID
				break
			}
		}
	}
	if target == "" && len(a.containers) > 0 {
		target = a.orderedContainers()[0].ID
	}
	a.selectedContainerIDs = nil
	if target != "" {
		a.selectContainer(target)
		a.containerAnchorID = target
	}
}

func (a *App) deselectContainer(id string) {
	if a.selectedContainerIDs == nil {
		return
	}
	delete(a.selectedContainerIDs, id)
	a.containerBulkDeleteConfirm = false
	a.syncContainerPrimaryAfterToggle()
}

// =============================================================================
// Images ordering & multi-selection (local cached images only)
// =============================================================================

// orderedImages returns all local cached images in canonical display order: in-use first, then unused.
func (a *App) orderedImages() []dokar.ImageRecord {
	used, unused := a.splitFilteredImages("")
	out := make([]dokar.ImageRecord, 0, len(used)+len(unused))
	out = append(out, used...)
	out = append(out, unused...)
	return out
}

// splitFilteredImages splits local cached images into used and unused groups filtered by query.
func (a *App) splitFilteredImages(query string) (used, unused []dokar.ImageRecord) {
	q := strings.TrimSpace(strings.ToLower(query))
	for _, img := range a.imageStore.Images {
		if q != "" {
			hay := strings.ToLower(img.DisplayRef + " " + img.CanonicalRef + " " + img.ManifestDigest)
			if !strings.Contains(hay, q) {
				continue
			}
		}
		if len(img.UsedBy) > 0 {
			used = append(used, img)
		} else {
			unused = append(unused, img)
		}
	}
	return used, unused
}

// visibleImages returns currently visible (filtered) local images in exact list display order.
func (a *App) visibleImages() []dokar.ImageRecord {
	used, unused := a.splitFilteredImages(a.filterQuery)
	out := make([]dokar.ImageRecord, 0, len(used)+len(unused))
	out = append(out, used...)
	out = append(out, unused...)
	return out
}

func (a *App) isImageSelected(ref string) bool {
	if ref == "" || a.selectedPullID != "" {
		return false
	}
	if a.selectedImageRefs != nil {
		return a.selectedImageRefs[ref]
	}
	return ref == a.selectedImageRef
}

func (a *App) selectedImageCount() int {
	if a.selectedPullID != "" {
		return 0
	}
	if a.selectedImageRefs != nil {
		return len(a.selectedImageRefs)
	}
	if a.selectedImageRef != "" {
		return 1
	}
	return 0
}

func (a *App) isImageMultiSelect() bool {
	return a.selectedImageCount() >= 2
}


func (a *App) allVisibleImagesSelected() bool {
	visible := a.visibleImages()
	if len(visible) == 0 {
		return false
	}
	for _, img := range visible {
		if !a.isImageSelected(img.CanonicalRef) {
			return false
		}
	}
	return true
}

func (a *App) selectedImagesInOrder() []dokar.ImageRecord {
	if a.selectedPullID != "" {
		return nil
	}
	if a.selectedImageRefs == nil {
		if sel := a.selectedImage(); sel != nil {
			return []dokar.ImageRecord{*sel}
		}
		return nil
	}
	ordered := a.orderedImages()
	out := make([]dokar.ImageRecord, 0, len(a.selectedImageRefs))
	for _, img := range ordered {
		if a.selectedImageRefs[img.CanonicalRef] {
			out = append(out, img)
		}
	}
	return out
}

func (a *App) handleImageRowClick(ref string, mods ui.Modifiers) {
	if ref == "" {
		return
	}
	a.selectedPullID = ""
	a.confirmDeleteImageID = ""
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false

	// Shift-click: contiguous range from anchor to clicked local image in visible/filtered order.
	if mods&ui.Shift != 0 {
		visible := a.visibleImages()
		anchor := a.imageAnchorRef
		if anchor == "" {
			anchor = a.selectedImageRef
		}
		anchorIdx, clickIdx := -1, -1
		for i, img := range visible {
			if img.CanonicalRef == anchor {
				anchorIdx = i
			}
			if img.CanonicalRef == ref {
				clickIdx = i
			}
		}
		if clickIdx < 0 {
			return
		}
		if anchorIdx < 0 {
			anchorIdx = clickIdx
			a.imageAnchorRef = ref
		}
		lo, hi := anchorIdx, clickIdx
		if lo > hi {
			lo, hi = hi, lo
		}
		var next map[string]bool
		if mods&ui.Cmd != 0 {
			next = make(map[string]bool, len(a.selectedImageRefs)+(hi-lo+1))
			for k, v := range a.selectedImageRefs {
				if v {
					next[k] = true
				}
			}
			if len(next) == 0 && a.selectedImageRef != "" {
				next[a.selectedImageRef] = true
			}
		} else {
			next = make(map[string]bool, hi-lo+1)
		}
		for i := lo; i <= hi; i++ {
			next[visible[i].CanonicalRef] = true
		}
		if a.imageAnchorRef == "" {
			a.imageAnchorRef = visible[anchorIdx].CanonicalRef
		}
		if len(next) == 1 {
			a.selectedImageRefs = nil
			a.selectedImageRef = ref
			return
		}
		a.selectedImageRefs = next
		a.selectedImageRef = ref
		return
	}

	// Cmd-click: toggle local image in/out of selection set (keeping at least 1 selected item).
	if mods&ui.Cmd != 0 {
		if a.selectedImageRefs == nil {
			if a.selectedImageRef == ref {
				a.imageAnchorRef = ref
				return
			}
			a.selectedImageRefs = make(map[string]bool, 2)
			if a.selectedImageRef != "" {
				a.selectedImageRefs[a.selectedImageRef] = true
			}
		}
		if a.selectedImageRefs[ref] {
			if len(a.selectedImageRefs) > 1 {
				delete(a.selectedImageRefs, ref)
			}
		} else {
			a.selectedImageRefs[ref] = true
			a.selectedImageRef = ref
			a.imageAnchorRef = ref
		}
		a.syncImagePrimaryAfterToggle()
		return
	}

	// Plain click: single selection.
	a.selectedImageRefs = nil
	a.imageAnchorRef = ref
	a.selectedImageRef = ref
}

func (a *App) syncImagePrimaryAfterToggle() {
	switch len(a.selectedImageRefs) {
	case 0:
		a.selectedImageRef = ""
		a.selectedImageRefs = nil
	case 1:
		var only string
		for k := range a.selectedImageRefs {
			only = k
		}
		a.selectedImageRef = only
		a.imageAnchorRef = only
		a.selectedImageRefs = nil
	default:
		if !a.selectedImageRefs[a.selectedImageRef] {
			for _, img := range a.orderedImages() {
				if a.selectedImageRefs[img.CanonicalRef] {
					a.selectedImageRef = img.CanonicalRef
					break
				}
			}
		}
		if !a.selectedImageRefs[a.imageAnchorRef] {
			a.imageAnchorRef = a.selectedImageRef
		}
	}
}

// stepImageSelection implements native macOS Up/Down and Shift+Up/Shift+Down list navigation for local images.
func (a *App) stepImageSelection(delta int, extend bool) {
	visible := a.visibleImages()
	if len(visible) == 0 {
		return
	}
	wasPull := a.selectedPullID != ""
	a.selectedPullID = ""
	a.confirmDeleteImageID = ""
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false

	curIdx := -1
	if !wasPull {
		for i, img := range visible {
			if img.CanonicalRef == a.selectedImageRef {
				curIdx = i
				break
			}
		}
	}

	var nextIdx int
	if curIdx < 0 {
		if delta > 0 {
			nextIdx = 0
		} else {
			nextIdx = len(visible) - 1
		}
	} else {
		nextIdx = curIdx + delta
		if nextIdx < 0 {
			nextIdx = 0
		} else if nextIdx >= len(visible) {
			nextIdx = len(visible) - 1
		}
	}

	nextRef := visible[nextIdx].CanonicalRef
	if !extend {
		a.selectedImageRefs = nil
		a.imageAnchorRef = nextRef
		a.selectedImageRef = nextRef
		return
	}

	anchor := a.imageAnchorRef
	if anchor == "" {
		anchor = a.selectedImageRef
	}
	anchorIdx := -1
	if !wasPull {
		for i, img := range visible {
			if img.CanonicalRef == anchor {
				anchorIdx = i
				break
			}
		}
	}
	if anchorIdx < 0 {
		anchorIdx = curIdx
		if anchorIdx < 0 {
			anchorIdx = nextIdx
		}
		a.imageAnchorRef = visible[anchorIdx].CanonicalRef
	}

	lo, hi := anchorIdx, nextIdx
	if lo > hi {
		lo, hi = hi, lo
	}
	if lo == hi {
		a.selectedImageRefs = nil
		a.imageAnchorRef = nextRef
		a.selectedImageRef = nextRef
		return
	}
	next := make(map[string]bool, hi-lo+1)
	for i := lo; i <= hi; i++ {
		next[visible[i].CanonicalRef] = true
	}
	a.selectedImageRefs = next
	a.selectedImageRef = nextRef
}

func (a *App) selectAllVisibleImages() {
	visible := a.visibleImages()
	if len(visible) == 0 {
		return
	}
	a.selectedPullID = ""
	a.confirmDeleteImageID = ""
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false
	if len(visible) == 1 {
		a.selectedImageRef = visible[0].CanonicalRef
		a.imageAnchorRef = visible[0].CanonicalRef
		a.selectedImageRefs = nil
		return
	}
	next := make(map[string]bool, len(visible))
	for _, img := range visible {
		next[img.CanonicalRef] = true
	}
	a.selectedImageRefs = next
	a.imageAnchorRef = visible[0].CanonicalRef
	if !next[a.selectedImageRef] {
		a.selectedImageRef = visible[0].CanonicalRef
	}
}

func (a *App) exitImageMultiSelect() {
	a.confirmDeleteImageID = ""
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false
	target := a.selectedImageRef
	if target != "" {
		found := false
		for _, img := range a.imageStore.Images {
			if img.CanonicalRef == target {
				found = true
				break
			}
		}
		if !found {
			target = ""
		}
	}
	if target == "" && len(a.selectedImageRefs) > 0 {
		for _, img := range a.orderedImages() {
			if a.selectedImageRefs[img.CanonicalRef] {
				target = img.CanonicalRef
				break
			}
		}
	}
	if target == "" && len(a.imageStore.Images) > 0 {
		target = a.orderedImages()[0].CanonicalRef
	}
	a.selectedImageRefs = nil
	a.selectedImageRef = target
	a.imageAnchorRef = target
}

func (a *App) deselectImage(ref string) {
	if a.selectedImageRefs == nil {
		return
	}
	delete(a.selectedImageRefs, ref)
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false
	a.syncImagePrimaryAfterToggle()
}

// =============================================================================
// Async Bulk Operations with Live Progress & Aggregated Error Reporting
// =============================================================================

func (a *App) bulkStartContainers(recs []dokar.ContainerRecord) {
	var targets []bulkItem
	for _, r := range recs {
		if !r.IsRunning() {
			targets = append(targets, bulkItem{id: r.ID, label: r.Name})
		}
	}
	a.runBulkItems(PageContainers, "Starting", targets, bulkContainerConcurrency, 2*time.Minute, func(ctx context.Context, item bulkItem) error {
		return a.client.Start(ctx, item.id)
	})
}

func (a *App) bulkStopContainers(recs []dokar.ContainerRecord) {
	var targets []bulkItem
	for _, r := range recs {
		if r.IsRunning() {
			if a.termContainerID == r.ID {
				a.closeTerminal()
			}
			targets = append(targets, bulkItem{id: r.ID, label: r.Name})
		}
	}
	a.runBulkItems(PageContainers, "Stopping", targets, bulkContainerConcurrency, 30*time.Second, func(ctx context.Context, item bulkItem) error {
		return a.client.Stop(ctx, item.id)
	})
}

func (a *App) bulkRestartContainers(recs []dokar.ContainerRecord) {
	targets := make([]bulkItem, 0, len(recs))
	for _, r := range recs {
		if a.termContainerID == r.ID {
			a.closeTerminal()
		}
		targets = append(targets, bulkItem{id: r.ID, label: r.Name})
	}
	a.runBulkItems(PageContainers, "Restarting", targets, bulkContainerConcurrency, 2*time.Minute, func(ctx context.Context, item bulkItem) error {
		return a.client.Restart(ctx, item.id)
	})
}

func (a *App) bulkRemoveContainers(recs []dokar.ContainerRecord, includeRunning bool) {
	type rmTarget struct {
		item  bulkItem
		force bool
	}
	var list []rmTarget
	for _, r := range recs {
		if r.IsRunning() && !includeRunning {
			continue
		}
		if a.termContainerID == r.ID {
			a.closeTerminal()
		}
		list = append(list, rmTarget{
			item:  bulkItem{id: r.ID, label: r.Name},
			force: r.IsRunning(),
		})
	}
	if len(list) == 0 {
		return
	}
	targets := make([]bulkItem, len(list))
	forceByID := make(map[string]bool, len(list))
	for i, t := range list {
		targets[i] = t.item
		forceByID[t.item.id] = t.force
	}
	// Run removals sequentially to keep $DOKAR_HOME state mutations clean and deterministic.
	a.runBulkItems(PageContainers, "Deleting", targets, 1, 30*time.Second, func(ctx context.Context, item bulkItem) error {
		return a.client.Remove(ctx, item.id, forceByID[item.id])
	})
}

func (a *App) bulkRemoveImages(imgs []dokar.ImageRecord, includeInUse bool) {
	targets := make([]bulkItem, 0, len(imgs))
	for _, img := range imgs {
		if len(img.UsedBy) > 0 && !includeInUse {
			continue
		}
		targets = append(targets, bulkItem{id: img.CanonicalRef, label: img.DisplayRef})
	}
	if len(targets) == 0 {
		return
	}
	// Run image removals sequentially so $DOKAR_HOME/oci/index.dat and blob GC stay consistent.
	a.runBulkItems(PageImages, "Deleting", targets, 1, 30*time.Second, func(ctx context.Context, item bulkItem) error {
		return a.client.RemoveImageWithForce(ctx, item.id, includeInUse)
	})
}

// =============================================================================
// Volumes ordering & multi-selection
// =============================================================================

func (a *App) filteredVolumes(query string) []dokar.VolumeRecord {
	q := strings.TrimSpace(strings.ToLower(query))
	if q == "" {
		return a.volumes
	}
	var out []dokar.VolumeRecord
	for _, v := range a.volumes {
		hay := strings.ToLower(v.Name + " " + v.Driver + " " + v.Mountpoint)
		if strings.Contains(hay, q) {
			out = append(out, v)
		}
	}
	return out
}

func (a *App) visibleVolumes() []dokar.VolumeRecord {
	return a.filteredVolumes(a.filterQuery)
}

func (a *App) isVolumeSelected(name string) bool {
	if name == "" {
		return false
	}
	if a.selectedVolumeNames != nil {
		return a.selectedVolumeNames[name]
	}
	return name == a.selectedVolumeName
}

func (a *App) selectedVolumeCount() int {
	if a.selectedVolumeNames != nil {
		return len(a.selectedVolumeNames)
	}
	if a.selectedVolumeName != "" {
		return 1
	}
	return 0
}

func (a *App) isVolumeMultiSelect() bool {
	return a.selectedVolumeCount() >= 2
}

func (a *App) allVisibleVolumesSelected() bool {
	visible := a.visibleVolumes()
	if len(visible) == 0 {
		return false
	}
	for _, v := range visible {
		if !a.isVolumeSelected(v.Name) {
			return false
		}
	}
	return true
}

func (a *App) selectedVolumesInOrder() []dokar.VolumeRecord {
	if a.selectedVolumeNames == nil {
		if sel := a.selectedVolume(); sel != nil {
			return []dokar.VolumeRecord{*sel}
		}
		return nil
	}
	out := make([]dokar.VolumeRecord, 0, len(a.selectedVolumeNames))
	for _, v := range a.volumes {
		if a.selectedVolumeNames[v.Name] {
			out = append(out, v)
		}
	}
	return out
}

func (a *App) handleVolumeRowClick(name string, mods ui.Modifiers) {
	if name == "" {
		return
	}
	a.volumeDeleteConfirm = false
	a.volumeBulkDeleteConfirm = false
	a.volumeBulkDeleteForce = false

	if mods&ui.Shift != 0 {
		visible := a.visibleVolumes()
		anchor := a.volumeAnchorName
		if anchor == "" {
			anchor = a.selectedVolumeName
		}
		anchorIdx, clickIdx := -1, -1
		for i, v := range visible {
			if v.Name == anchor {
				anchorIdx = i
			}
			if v.Name == name {
				clickIdx = i
			}
		}
		if clickIdx < 0 {
			return
		}
		if anchorIdx < 0 {
			anchorIdx = clickIdx
			a.volumeAnchorName = name
		}
		lo, hi := anchorIdx, clickIdx
		if lo > hi {
			lo, hi = hi, lo
		}
		var next map[string]bool
		if mods&ui.Cmd != 0 {
			next = make(map[string]bool, len(a.selectedVolumeNames)+(hi-lo+1))
			for k, v := range a.selectedVolumeNames {
				if v {
					next[k] = true
				}
			}
			if len(next) == 0 && a.selectedVolumeName != "" {
				next[a.selectedVolumeName] = true
			}
		} else {
			next = make(map[string]bool, hi-lo+1)
		}
		for i := lo; i <= hi; i++ {
			next[visible[i].Name] = true
		}
		if a.volumeAnchorName == "" {
			a.volumeAnchorName = visible[anchorIdx].Name
		}
		if len(next) == 1 {
			a.selectedVolumeNames = nil
			a.selectedVolumeName = name
			return
		}
		a.selectedVolumeNames = next
		a.selectedVolumeName = name
		return
	}

	if mods&ui.Cmd != 0 {
		if a.selectedVolumeNames == nil {
			if a.selectedVolumeName == name {
				a.volumeAnchorName = name
				return
			}
			a.selectedVolumeNames = make(map[string]bool, 2)
			if a.selectedVolumeName != "" {
				a.selectedVolumeNames[a.selectedVolumeName] = true
			}
		}
		if a.selectedVolumeNames[name] {
			if len(a.selectedVolumeNames) > 1 {
				delete(a.selectedVolumeNames, name)
			}
		} else {
			a.selectedVolumeNames[name] = true
			a.selectedVolumeName = name
			a.volumeAnchorName = name
		}
		a.syncVolumePrimaryAfterToggle()
		return
	}

	a.selectedVolumeNames = nil
	a.selectedVolumeName = name
	a.volumeAnchorName = name
}

func (a *App) syncVolumePrimaryAfterToggle() {
	switch len(a.selectedVolumeNames) {
	case 0:
		a.selectedVolumeName = ""
		a.selectedVolumeNames = nil
	case 1:
		for k := range a.selectedVolumeNames {
			a.selectedVolumeName = k
			a.volumeAnchorName = k
		}
		a.selectedVolumeNames = nil
	default:
		if !a.selectedVolumeNames[a.selectedVolumeName] {
			for _, v := range a.volumes {
				if a.selectedVolumeNames[v.Name] {
					a.selectedVolumeName = v.Name
					break
				}
			}
		}
		if !a.selectedVolumeNames[a.volumeAnchorName] {
			a.volumeAnchorName = a.selectedVolumeName
		}
	}
}

func (a *App) stepVolumeSelection(delta int, extend bool) {
	visible := a.visibleVolumes()
	if len(visible) == 0 {
		return
	}
	a.volumeDeleteConfirm = false
	a.volumeBulkDeleteConfirm = false
	a.volumeBulkDeleteForce = false

	curIdx := -1
	for i, v := range visible {
		if v.Name == a.selectedVolumeName {
			curIdx = i
			break
		}
	}
	var nextIdx int
	if curIdx < 0 {
		if delta > 0 {
			nextIdx = 0
		} else {
			nextIdx = len(visible) - 1
		}
	} else {
		nextIdx = curIdx + delta
		if nextIdx < 0 {
			nextIdx = 0
		} else if nextIdx >= len(visible) {
			nextIdx = len(visible) - 1
		}
	}
	nextName := visible[nextIdx].Name
	if !extend {
		a.selectedVolumeNames = nil
		a.selectedVolumeName = nextName
		a.volumeAnchorName = nextName
		return
	}
	anchor := a.volumeAnchorName
	if anchor == "" {
		anchor = a.selectedVolumeName
	}
	anchorIdx := -1
	for i, v := range visible {
		if v.Name == anchor {
			anchorIdx = i
			break
		}
	}
	if anchorIdx < 0 {
		anchorIdx = nextIdx
		a.volumeAnchorName = nextName
	}
	lo, hi := anchorIdx, nextIdx
	if lo > hi {
		lo, hi = hi, lo
	}
	if lo == hi {
		a.selectedVolumeNames = nil
		a.selectedVolumeName = nextName
		return
	}
	next := make(map[string]bool, hi-lo+1)
	for i := lo; i <= hi; i++ {
		next[visible[i].Name] = true
	}
	a.selectedVolumeNames = next
	a.selectedVolumeName = nextName
}

func (a *App) selectAllVisibleVolumes() {
	visible := a.visibleVolumes()
	if len(visible) == 0 {
		return
	}
	a.volumeDeleteConfirm = false
	a.volumeBulkDeleteConfirm = false
	a.volumeBulkDeleteForce = false
	if len(visible) == 1 {
		a.selectedVolumeNames = nil
		a.selectedVolumeName = visible[0].Name
		a.volumeAnchorName = visible[0].Name
		return
	}
	next := make(map[string]bool, len(visible))
	for _, v := range visible {
		next[v.Name] = true
	}
	a.selectedVolumeNames = next
	if !next[a.selectedVolumeName] {
		a.selectedVolumeName = visible[0].Name
	}
	if !next[a.volumeAnchorName] {
		a.volumeAnchorName = visible[0].Name
	}
}

func (a *App) exitVolumeMultiSelect() {
	a.volumeBulkDeleteConfirm = false
	a.volumeBulkDeleteForce = false
	target := a.selectedVolumeName
	if target != "" && len(a.selectedVolumeNames) > 0 && !a.selectedVolumeNames[target] {
		target = ""
	}
	if target == "" && len(a.selectedVolumeNames) > 0 {
		for _, v := range a.volumes {
			if a.selectedVolumeNames[v.Name] {
				target = v.Name
				break
			}
		}
	}
	if target == "" && len(a.volumes) > 0 {
		target = a.volumes[0].Name
	}
	a.selectedVolumeNames = nil
	a.selectedVolumeName = target
	a.volumeAnchorName = target
}

func (a *App) deselectVolume(name string) {
	if a.selectedVolumeNames == nil {
		return
	}
	delete(a.selectedVolumeNames, name)
	a.volumeBulkDeleteConfirm = false
	a.volumeBulkDeleteForce = false
	a.syncVolumePrimaryAfterToggle()
}

func (a *App) bulkRemoveVolumes(vols []dokar.VolumeRecord, includeInUse bool) {
	targets := make([]bulkItem, 0, len(vols))
	forceByName := make(map[string]bool, len(vols))
	for _, v := range vols {
		if v.InUse() && !includeInUse {
			continue
		}
		targets = append(targets, bulkItem{id: v.Name, label: v.Name})
		forceByName[v.Name] = v.RunningCount > 0 || includeInUse
	}
	if len(targets) == 0 {
		return
	}
	a.runBulkItems(PageVolumes, "Deleting", targets, 1, 30*time.Second, func(ctx context.Context, item bulkItem) error {
		return a.client.RemoveVolume(ctx, item.id, forceByName[item.id])
	})
}

// =============================================================================
// Networks ordering & multi-selection
// =============================================================================

func (a *App) filteredNetworks(query string) []dokar.NetworkRecord {
	q := strings.TrimSpace(strings.ToLower(query))
	if q == "" {
		return a.networks
	}
	var out []dokar.NetworkRecord
	for _, n := range a.networks {
		hay := strings.ToLower(n.Name + " " + n.ID + " " + n.Driver + " " + n.Subnet)
		if strings.Contains(hay, q) {
			out = append(out, n)
		}
	}
	return out
}

func (a *App) visibleNetworks() []dokar.NetworkRecord {
	return a.filteredNetworks(a.filterQuery)
}

func (a *App) isNetworkSelected(name string) bool {
	if name == "" {
		return false
	}
	if a.selectedNetworkNames != nil {
		return a.selectedNetworkNames[name]
	}
	return name == a.selectedNetworkName
}

func (a *App) selectedNetworkCount() int {
	if a.selectedNetworkNames != nil {
		return len(a.selectedNetworkNames)
	}
	if a.selectedNetworkName != "" {
		return 1
	}
	return 0
}

func (a *App) isNetworkMultiSelect() bool {
	return a.selectedNetworkCount() >= 2
}

func (a *App) allVisibleNetworksSelected() bool {
	visible := a.visibleNetworks()
	if len(visible) == 0 {
		return false
	}
	for _, n := range visible {
		if !a.isNetworkSelected(n.Name) {
			return false
		}
	}
	return true
}

func (a *App) selectedNetworksInOrder() []dokar.NetworkRecord {
	if a.selectedNetworkNames == nil {
		if sel := a.selectedNetwork(); sel != nil {
			return []dokar.NetworkRecord{*sel}
		}
		return nil
	}
	out := make([]dokar.NetworkRecord, 0, len(a.selectedNetworkNames))
	for _, n := range a.networks {
		if a.selectedNetworkNames[n.Name] {
			out = append(out, n)
		}
	}
	return out
}

func (a *App) handleNetworkRowClick(name string, mods ui.Modifiers) {
	if name == "" {
		return
	}
	a.networkDeleteConfirm = false
	a.networkBulkDeleteConfirm = false

	if mods&ui.Shift != 0 {
		visible := a.visibleNetworks()
		anchor := a.networkAnchorName
		if anchor == "" {
			anchor = a.selectedNetworkName
		}
		anchorIdx, clickIdx := -1, -1
		for i, n := range visible {
			if n.Name == anchor {
				anchorIdx = i
			}
			if n.Name == name {
				clickIdx = i
			}
		}
		if clickIdx < 0 {
			return
		}
		if anchorIdx < 0 {
			anchorIdx = clickIdx
			a.networkAnchorName = name
		}
		lo, hi := anchorIdx, clickIdx
		if lo > hi {
			lo, hi = hi, lo
		}
		var next map[string]bool
		if mods&ui.Cmd != 0 {
			next = make(map[string]bool, len(a.selectedNetworkNames)+(hi-lo+1))
			for k, v := range a.selectedNetworkNames {
				if v {
					next[k] = true
				}
			}
			if len(next) == 0 && a.selectedNetworkName != "" {
				next[a.selectedNetworkName] = true
			}
		} else {
			next = make(map[string]bool, hi-lo+1)
		}
		for i := lo; i <= hi; i++ {
			next[visible[i].Name] = true
		}
		if a.networkAnchorName == "" {
			a.networkAnchorName = visible[anchorIdx].Name
		}
		if len(next) == 1 {
			a.selectedNetworkNames = nil
			a.selectedNetworkName = name
			return
		}
		a.selectedNetworkNames = next
		a.selectedNetworkName = name
		return
	}

	if mods&ui.Cmd != 0 {
		if a.selectedNetworkNames == nil {
			if a.selectedNetworkName == name {
				a.networkAnchorName = name
				return
			}
			a.selectedNetworkNames = make(map[string]bool, 2)
			if a.selectedNetworkName != "" {
				a.selectedNetworkNames[a.selectedNetworkName] = true
			}
		}
		if a.selectedNetworkNames[name] {
			if len(a.selectedNetworkNames) > 1 {
				delete(a.selectedNetworkNames, name)
			}
		} else {
			a.selectedNetworkNames[name] = true
			a.selectedNetworkName = name
			a.networkAnchorName = name
		}
		a.syncNetworkPrimaryAfterToggle()
		return
	}

	a.selectedNetworkNames = nil
	a.selectedNetworkName = name
	a.networkAnchorName = name
}

func (a *App) syncNetworkPrimaryAfterToggle() {
	switch len(a.selectedNetworkNames) {
	case 0:
		a.selectedNetworkName = ""
		a.selectedNetworkNames = nil
	case 1:
		for k := range a.selectedNetworkNames {
			a.selectedNetworkName = k
			a.networkAnchorName = k
		}
		a.selectedNetworkNames = nil
	default:
		if !a.selectedNetworkNames[a.selectedNetworkName] {
			for _, n := range a.networks {
				if a.selectedNetworkNames[n.Name] {
					a.selectedNetworkName = n.Name
					break
				}
			}
		}
		if !a.selectedNetworkNames[a.networkAnchorName] {
			a.networkAnchorName = a.selectedNetworkName
		}
	}
}

func (a *App) stepNetworkSelection(delta int, extend bool) {
	visible := a.visibleNetworks()
	if len(visible) == 0 {
		return
	}
	a.networkDeleteConfirm = false
	a.networkBulkDeleteConfirm = false

	curIdx := -1
	for i, n := range visible {
		if n.Name == a.selectedNetworkName {
			curIdx = i
			break
		}
	}
	var nextIdx int
	if curIdx < 0 {
		if delta > 0 {
			nextIdx = 0
		} else {
			nextIdx = len(visible) - 1
		}
	} else {
		nextIdx = curIdx + delta
		if nextIdx < 0 {
			nextIdx = 0
		} else if nextIdx >= len(visible) {
			nextIdx = len(visible) - 1
		}
	}
	nextName := visible[nextIdx].Name
	if !extend {
		a.selectedNetworkNames = nil
		a.selectedNetworkName = nextName
		a.networkAnchorName = nextName
		return
	}
	anchor := a.networkAnchorName
	if anchor == "" {
		anchor = a.selectedNetworkName
	}
	anchorIdx := -1
	for i, n := range visible {
		if n.Name == anchor {
			anchorIdx = i
			break
		}
	}
	if anchorIdx < 0 {
		anchorIdx = nextIdx
		a.networkAnchorName = nextName
	}
	lo, hi := anchorIdx, nextIdx
	if lo > hi {
		lo, hi = hi, lo
	}
	if lo == hi {
		a.selectedNetworkNames = nil
		a.selectedNetworkName = nextName
		return
	}
	next := make(map[string]bool, hi-lo+1)
	for i := lo; i <= hi; i++ {
		next[visible[i].Name] = true
	}
	a.selectedNetworkNames = next
	a.selectedNetworkName = nextName
}

func (a *App) selectAllVisibleNetworks() {
	visible := a.visibleNetworks()
	if len(visible) == 0 {
		return
	}
	a.networkDeleteConfirm = false
	a.networkBulkDeleteConfirm = false
	if len(visible) == 1 {
		a.selectedNetworkNames = nil
		a.selectedNetworkName = visible[0].Name
		a.networkAnchorName = visible[0].Name
		return
	}
	next := make(map[string]bool, len(visible))
	for _, n := range visible {
		next[n.Name] = true
	}
	a.selectedNetworkNames = next
	if !next[a.selectedNetworkName] {
		a.selectedNetworkName = visible[0].Name
	}
	if !next[a.networkAnchorName] {
		a.networkAnchorName = visible[0].Name
	}
}

func (a *App) exitNetworkMultiSelect() {
	a.networkBulkDeleteConfirm = false
	target := a.selectedNetworkName
	if target != "" && len(a.selectedNetworkNames) > 0 && !a.selectedNetworkNames[target] {
		target = ""
	}
	if target == "" && len(a.selectedNetworkNames) > 0 {
		for _, n := range a.networks {
			if a.selectedNetworkNames[n.Name] {
				target = n.Name
				break
			}
		}
	}
	if target == "" && len(a.networks) > 0 {
		target = a.networks[0].Name
	}
	a.selectedNetworkNames = nil
	a.selectedNetworkName = target
	a.networkAnchorName = target
}

func (a *App) deselectNetwork(name string) {
	if a.selectedNetworkNames == nil {
		return
	}
	delete(a.selectedNetworkNames, name)
	a.networkBulkDeleteConfirm = false
	a.syncNetworkPrimaryAfterToggle()
}

// bulkRemoveNetworks deletes only removable (non-built-in, no running containers) networks.
func (a *App) bulkRemoveNetworks(nets []dokar.NetworkRecord) {
	targets := make([]bulkItem, 0, len(nets))
	for _, n := range nets {
		if n.Builtin || n.RunningCount > 0 {
			continue
		}
		targets = append(targets, bulkItem{id: n.Name, label: n.Name})
	}
	if len(targets) == 0 {
		return
	}
	a.runBulkItems(PageNetworks, "Deleting", targets, 1, 30*time.Second, func(ctx context.Context, item bulkItem) error {
		return a.client.RemoveNetwork(ctx, item.id)
	})
}

// =============================================================================
// Snapshots ordering & multi-selection
// =============================================================================

func (a *App) filteredSnapshots(query string) []dokar.SnapshotRecord {
	q := strings.TrimSpace(strings.ToLower(query))
	if q == "" {
		return a.snapshots
	}
	var out []dokar.SnapshotRecord
	for _, s := range a.snapshots {
		hay := strings.ToLower(s.Info.Name + " " + s.Info.Source + " " + s.Info.Image)
		if strings.Contains(hay, q) {
			out = append(out, s)
		}
	}
	return out
}

func (a *App) visibleSnapshots() []dokar.SnapshotRecord {
	return a.filteredSnapshots(a.filterQuery)
}

func (a *App) isSnapshotSelected(name string) bool {
	if name == "" {
		return false
	}
	if a.selectedSnapshotNames != nil {
		return a.selectedSnapshotNames[name]
	}
	return name == a.selectedSnapshotName
}

func (a *App) selectedSnapshotCount() int {
	if a.selectedSnapshotNames != nil {
		return len(a.selectedSnapshotNames)
	}
	if a.selectedSnapshotName != "" {
		return 1
	}
	return 0
}

func (a *App) isSnapshotMultiSelect() bool {
	return a.selectedSnapshotCount() >= 2
}

func (a *App) allVisibleSnapshotsSelected() bool {
	visible := a.visibleSnapshots()
	if len(visible) == 0 {
		return false
	}
	for _, s := range visible {
		if !a.isSnapshotSelected(s.Info.Name) {
			return false
		}
	}
	return true
}

func (a *App) selectedSnapshotsInOrder() []dokar.SnapshotRecord {
	if a.selectedSnapshotNames == nil {
		if sel := a.selectedSnapshot(); sel != nil {
			return []dokar.SnapshotRecord{*sel}
		}
		return nil
	}
	out := make([]dokar.SnapshotRecord, 0, len(a.selectedSnapshotNames))
	for _, s := range a.snapshots {
		if a.selectedSnapshotNames[s.Info.Name] {
			out = append(out, s)
		}
	}
	return out
}

func (a *App) handleSnapshotRowClick(name string, mods ui.Modifiers) {
	if name == "" {
		return
	}
	a.snapshotDeleteConfirm = false
	a.snapshotBulkDeleteConfirm = false

	if mods&ui.Shift != 0 {
		visible := a.visibleSnapshots()
		anchor := a.snapshotAnchorName
		if anchor == "" {
			anchor = a.selectedSnapshotName
		}
		anchorIdx, clickIdx := -1, -1
		for i, s := range visible {
			if s.Info.Name == anchor {
				anchorIdx = i
			}
			if s.Info.Name == name {
				clickIdx = i
			}
		}
		if clickIdx < 0 {
			return
		}
		if anchorIdx < 0 {
			anchorIdx = clickIdx
			a.snapshotAnchorName = name
		}
		lo, hi := anchorIdx, clickIdx
		if lo > hi {
			lo, hi = hi, lo
		}
		var next map[string]bool
		if mods&ui.Cmd != 0 {
			next = make(map[string]bool, len(a.selectedSnapshotNames)+(hi-lo+1))
			for k, v := range a.selectedSnapshotNames {
				if v {
					next[k] = true
				}
			}
			if len(next) == 0 && a.selectedSnapshotName != "" {
				next[a.selectedSnapshotName] = true
			}
		} else {
			next = make(map[string]bool, hi-lo+1)
		}
		for i := lo; i <= hi; i++ {
			next[visible[i].Info.Name] = true
		}
		if a.snapshotAnchorName == "" {
			a.snapshotAnchorName = visible[anchorIdx].Info.Name
		}
		if len(next) == 1 {
			a.selectedSnapshotNames = nil
			a.selectedSnapshotName = name
			return
		}
		a.selectedSnapshotNames = next
		a.selectedSnapshotName = name
		return
	}

	if mods&ui.Cmd != 0 {
		if a.selectedSnapshotNames == nil {
			if a.selectedSnapshotName == name {
				a.snapshotAnchorName = name
				return
			}
			a.selectedSnapshotNames = make(map[string]bool, 2)
			if a.selectedSnapshotName != "" {
				a.selectedSnapshotNames[a.selectedSnapshotName] = true
			}
		}
		if a.selectedSnapshotNames[name] {
			if len(a.selectedSnapshotNames) > 1 {
				delete(a.selectedSnapshotNames, name)
			}
		} else {
			a.selectedSnapshotNames[name] = true
			a.selectedSnapshotName = name
			a.snapshotAnchorName = name
		}
		a.syncSnapshotPrimaryAfterToggle()
		return
	}

	a.selectedSnapshotNames = nil
	a.selectedSnapshotName = name
	a.snapshotAnchorName = name
}

func (a *App) syncSnapshotPrimaryAfterToggle() {
	switch len(a.selectedSnapshotNames) {
	case 0:
		a.selectedSnapshotName = ""
		a.selectedSnapshotNames = nil
	case 1:
		for k := range a.selectedSnapshotNames {
			a.selectedSnapshotName = k
			a.snapshotAnchorName = k
		}
		a.selectedSnapshotNames = nil
	default:
		if !a.selectedSnapshotNames[a.selectedSnapshotName] {
			for _, s := range a.snapshots {
				if a.selectedSnapshotNames[s.Info.Name] {
					a.selectedSnapshotName = s.Info.Name
					break
				}
			}
		}
		if !a.selectedSnapshotNames[a.snapshotAnchorName] {
			a.snapshotAnchorName = a.selectedSnapshotName
		}
	}
}

func (a *App) stepSnapshotSelection(delta int, extend bool) {
	visible := a.visibleSnapshots()
	if len(visible) == 0 {
		return
	}
	a.snapshotDeleteConfirm = false
	a.snapshotBulkDeleteConfirm = false

	curIdx := -1
	for i, s := range visible {
		if s.Info.Name == a.selectedSnapshotName {
			curIdx = i
			break
		}
	}
	var nextIdx int
	if curIdx < 0 {
		if delta > 0 {
			nextIdx = 0
		} else {
			nextIdx = len(visible) - 1
		}
	} else {
		nextIdx = curIdx + delta
		if nextIdx < 0 {
			nextIdx = 0
		} else if nextIdx >= len(visible) {
			nextIdx = len(visible) - 1
		}
	}
	nextName := visible[nextIdx].Info.Name
	if !extend {
		a.selectedSnapshotNames = nil
		a.selectedSnapshotName = nextName
		a.snapshotAnchorName = nextName
		return
	}
	anchor := a.snapshotAnchorName
	if anchor == "" {
		anchor = a.selectedSnapshotName
	}
	anchorIdx := -1
	for i, s := range visible {
		if s.Info.Name == anchor {
			anchorIdx = i
			break
		}
	}
	if anchorIdx < 0 {
		anchorIdx = nextIdx
		a.snapshotAnchorName = nextName
	}
	lo, hi := anchorIdx, nextIdx
	if lo > hi {
		lo, hi = hi, lo
	}
	if lo == hi {
		a.selectedSnapshotNames = nil
		a.selectedSnapshotName = nextName
		return
	}
	next := make(map[string]bool, hi-lo+1)
	for i := lo; i <= hi; i++ {
		next[visible[i].Info.Name] = true
	}
	a.selectedSnapshotNames = next
	a.selectedSnapshotName = nextName
}

func (a *App) selectAllVisibleSnapshots() {
	visible := a.visibleSnapshots()
	if len(visible) == 0 {
		return
	}
	a.snapshotDeleteConfirm = false
	a.snapshotBulkDeleteConfirm = false
	if len(visible) == 1 {
		a.selectedSnapshotNames = nil
		a.selectedSnapshotName = visible[0].Info.Name
		a.snapshotAnchorName = visible[0].Info.Name
		return
	}
	next := make(map[string]bool, len(visible))
	for _, s := range visible {
		next[s.Info.Name] = true
	}
	a.selectedSnapshotNames = next
	if !next[a.selectedSnapshotName] {
		a.selectedSnapshotName = visible[0].Info.Name
	}
	if !next[a.snapshotAnchorName] {
		a.snapshotAnchorName = visible[0].Info.Name
	}
}

func (a *App) exitSnapshotMultiSelect() {
	a.snapshotBulkDeleteConfirm = false
	target := a.selectedSnapshotName
	if target != "" && len(a.selectedSnapshotNames) > 0 && !a.selectedSnapshotNames[target] {
		target = ""
	}
	if target == "" && len(a.selectedSnapshotNames) > 0 {
		for _, s := range a.snapshots {
			if a.selectedSnapshotNames[s.Info.Name] {
				target = s.Info.Name
				break
			}
		}
	}
	if target == "" && len(a.snapshots) > 0 {
		target = a.snapshots[0].Info.Name
	}
	a.selectedSnapshotNames = nil
	a.selectedSnapshotName = target
	a.snapshotAnchorName = target
}

func (a *App) deselectSnapshot(name string) {
	if a.selectedSnapshotNames == nil {
		return
	}
	delete(a.selectedSnapshotNames, name)
	a.snapshotBulkDeleteConfirm = false
	a.syncSnapshotPrimaryAfterToggle()
}

func (a *App) bulkRemoveSnapshots(snaps []dokar.SnapshotRecord) {
	targets := make([]bulkItem, 0, len(snaps))
	for _, s := range snaps {
		targets = append(targets, bulkItem{id: s.Info.Name, label: s.Info.Name})
	}
	if len(targets) == 0 {
		return
	}
	a.runBulkItems(PageSnapshots, "Deleting", targets, 1, 30*time.Second, func(ctx context.Context, item bulkItem) error {
		return a.client.RemoveSnapshot(ctx, item.id)
	})
}

func (a *App) runBulkItems(
	page int,
	verb string,
	targets []bulkItem,
	concurrency int,
	perItemTimeout time.Duration,
	op func(ctx context.Context, item bulkItem) error,
) {
	if a.isBusy() || len(targets) == 0 {
		return
	}
	if concurrency < 1 {
		concurrency = 1
	}
	if concurrency > len(targets) {
		concurrency = len(targets)
	}

	a.errorBanner = ""
	a.containerBulkDeleteConfirm = false
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false
	a.volumeBulkDeleteConfirm = false
	a.volumeBulkDeleteForce = false
	a.networkBulkDeleteConfirm = false
	a.snapshotBulkDeleteConfirm = false

	b := &bulkOp{
		page:      page,
		verb:      verb,
		total:     len(targets),
		completed: 0,
		current:   targets[0].label,
	}
	a.bulk = b
	a.busyAction = b.statusLine()

	batchCtx, batchCancel := context.WithCancel(context.Background())
	a.bulkCancel = batchCancel
	a.invalidateMain()

	go func() {
		defer batchCancel()

		itemErrs := make([]error, len(targets))
		var mu sync.Mutex
		completed := 0

		work := make(chan int, len(targets))
		for i := range targets {
			work <- i
		}
		close(work)

		var wg sync.WaitGroup
		for w := 0; w < concurrency; w++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for idx := range work {
					item := targets[idx]
					a.dispatch(func() {
						if a.bulk != nil {
							a.bulk.current = item.label
							a.busyAction = a.bulk.statusLine()
							a.invalidateMain()
						}
					})

					itemCtx, cancel := context.WithTimeout(batchCtx, perItemTimeout)
					err := op(itemCtx, item)
					cancel()

					mu.Lock()
					itemErrs[idx] = err
					completed++
					doneNow := completed
					mu.Unlock()

					a.dispatch(func() {
						if a.bulk != nil {
							a.bulk.completed = doneNow
							a.busyAction = a.bulk.statusLine()
							a.invalidateMain()
						}
					})
				}
			}()
		}
		wg.Wait()

		var failed []bulkItemError
		for i, err := range itemErrs {
			if err != nil {
				failed = append(failed, bulkItemError{label: targets[i].label, err: err})
			}
		}

		snap := a.readSnapshot()
		a.dispatch(func() {
			a.bulk = nil
			a.bulkCancel = nil
			a.busyAction = ""
			if a.page == PageVolumes {
				a.invalidateVolumeDiskCache()
				a.maybeRefreshVolumeDiskUsage(true)
			} else if a.page == PageSnapshots {
				a.invalidateSnapshotDiskCache()
				a.maybeRefreshSnapshotDiskUsage(true)
			}
			a.applySnapshot(snap)
			if len(failed) > 0 {
				a.errorBanner = formatBulkErrors(verb, len(targets), failed)
			}
			a.invalidateAll()
		})
	}()
}

func formatBulkErrors(verb string, total int, failed []bulkItemError) string {
	if len(failed) == 0 {
		return ""
	}
	action := strings.ToLower(verb)
	if len(failed) == 1 {
		return fmt.Sprintf("Failed %s %s: %s", action, failed[0].label, failed[0].err.Error())
	}
	const maxInline = 3
	parts := make([]string, 0, min(len(failed), maxInline))
	for i := 0; i < len(failed) && i < maxInline; i++ {
		parts = append(parts, fmt.Sprintf("%s (%s)", failed[i].label, failed[i].err.Error()))
	}
	msg := fmt.Sprintf("%d of %d failed %s: %s", len(failed), total, action, strings.Join(parts, "; "))
	if len(failed) > maxInline {
		msg += fmt.Sprintf(" (+%d more)", len(failed)-maxInline)
	}
	return msg
}
