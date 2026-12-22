package app

import (
	"context"
	"fmt"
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

// orderedContainers returns all containers in canonical display order: running first, then exited.
func (a *App) orderedContainers() []dokar.ContainerRecord {
	running, exited := a.splitFilteredContainers("")
	out := make([]dokar.ContainerRecord, 0, len(running)+len(exited))
	out = append(out, running...)
	out = append(out, exited...)
	return out
}

// splitFilteredContainers splits containers into running and exited groups filtered by query.
func (a *App) splitFilteredContainers(query string) (running, exited []dokar.ContainerRecord) {
	q := strings.TrimSpace(strings.ToLower(query))
	for _, rec := range a.containers {
		if q != "" {
			hay := strings.ToLower(rec.Name + " " + rec.Image + " " + rec.ID)
			if !strings.Contains(hay, q) {
				continue
			}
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
func (a *App) visibleContainers() []dokar.ContainerRecord {
	running, exited := a.splitFilteredContainers(a.filterQuery)
	out := make([]dokar.ContainerRecord, 0, len(running)+len(exited))
	out = append(out, running...)
	out = append(out, exited...)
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
