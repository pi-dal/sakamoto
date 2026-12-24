package tui

import (
	"context"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/core"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/pi-dal/sakamoto/internal/svc"
	"github.com/sagernet/sing-box/daemon"
)

// Update routes Bubble Tea events to one focused state transition per event family.
func (m *model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch v := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = v.Width, v.Height
	case tickMsg:
		if m.batch != nil {
			m.batch.expire(time.Now())
			m.refreshTestProgress()
		}
		return m, tea.Batch(tick(), queryService)
	case serviceMsg:
		return m, m.onService(v)
	case networkMsg:
		m.onNetwork(v)
	case connectedMsg:
		m.conn = v.client
		m.setDataVisible = v.setDataVisible
		m.syncDataVisibility()
		c := v.client
		return m, func() tea.Msg {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			if ms, err := c.ClashModeStatus(ctx); err == nil {
				return connectedModeMsg{client: c, mode: ms.CurrentMode}
			}
			return nil
		}
	case connectedModeMsg:
		if v.client == m.conn {
			m.mode = v.mode
		}
	case modeMsg:
		m.mode = string(v)
	case errMsg:
		wasConnected := m.conn != nil
		m.conn = nil
		m.setDataVisible = nil
		m.status = nil
		if wasConnected || len(m.groups) == 0 {
			m.groups = offlineGroups(m.cfgPath)
			m.rebuildRows()
		}
		if m.serviceState == "connected" {
			m.notice = "Reconnecting to the core"
		}
	case groupsMsg:
		m.groups = (*daemon.Groups)(v).Group
		m.rebuildRows()
		if m.batch != nil {
			m.batch.observe(m.groups)
			m.refreshTestProgress()
		}
	case statusMsg:
		m.status = (*daemon.Status)(v)
	case connsMsg:
		m.onConnections((*daemon.ConnectionEvents)(v))
	case logMsg:
		m.onLogs((*daemon.Log)(v))
	case testDispatchMsg:
		if m.batch == v.batch {
			m.batch.dispatched = true
			m.batch.deadline = v.completedAt.Add(sbclient.URLTestNodeWait)
			for tag := range v.errors {
				m.batch.results[tag] = -2
			}
			m.refreshTestProgress()
		}
	case s3SyncMsg:
		if v.err != nil {
			m.notice = "S3 sync failed: " + v.err.Error()
		} else {
			if latest, err := config.Load(m.cfgPath); err == nil {
				m.cfg = latest
				m.buildSettings()
			}
			m.notice = strings.Join(v.messages, "; ")
		}
	case importMsg:
		m.onImport(v)
	case actionMsg:
		m.onAction(v)
		return m, queryService
	case tea.MouseMsg:
		return m, m.onMouse(v)
	case tea.KeyMsg:
		return m, m.onKey(v)
	}
	return m, nil
}

func (m *model) onService(v serviceMsg) tea.Cmd {
	previous, wasSR := m.serviceState, m.shadowrocket
	m.serviceErr = v.err
	m.dnsState = v.dns
	m.shadowrocket = v.shadowrocket
	if v.err != nil {
		m.serviceState = "unavailable"
	} else {
		m.serviceState = v.state
	}
	if m.serviceState == "disconnected" {
		m.lastTest = nil
		m.networkState = ""
		m.netChecking = false
		m.nextNetworkProbe = time.Time{}
		m.networkProbeFailures = 0
		m.conflictStopping = false
	}
	if m.serviceState == "connected" && m.shadowrocket && !m.conflictStopping {
		m.conflictStopping = true
		m.notice = "Two TUNs conflict; stopping sakamoto and keeping Shadowrocket VPN"
		return func() tea.Msg {
			_, err := svc.Send("disconnect")
			return actionMsg{text: "sakamoto stopped; disconnect Shadowrocket VPN before reconnecting", err: err}
		}
	}
	if m.serviceState == "connected" && !m.shadowrocket && !m.netChecking &&
		(previous != "connected" || wasSR || m.nextNetworkProbe.IsZero() || !time.Now().Before(m.nextNetworkProbe)) {
		m.netChecking = true
		if m.networkState == "" {
			m.networkState = "Checking"
		}
		cfg := *m.cfg
		return func() tea.Msg { return diagnoseNetwork(&cfg) }
	}
	return nil
}
func (m *model) onNetwork(v networkMsg) {
	if m.serviceState != "connected" {
		return
	} // Ignore a late result after disconnect.
	m.netChecking = false
	if v.err != nil {
		// A single failed probe is Unverified, never "network down": the
		// shared core policy retries with a capped exponential backoff.
		m.networkProbeFailures++
		m.nextNetworkProbe = time.Now().Add(core.NextProbeRetry(m.networkProbeFailures))
		m.networkState = string(core.ProbeUnverified)
		m.notice = "TUN running; probe did not pass yet, retrying: " + v.err.Error()
	} else {
		m.networkProbeFailures = 0
		m.nextNetworkProbe = time.Now().Add(core.ProbeSuccessRefresh)
		m.networkState = "Available · " + v.path
		m.notice = "Network probe passed: " + v.path
	}
}
func (m *model) onConnections(ev *daemon.ConnectionEvents) {
	if ev.Reset_ {
		m.conns = map[string]*daemon.Connection{}
	}
	for _, e := range ev.Events {
		if e.Type == daemon.ConnectionEventType_CONNECTION_EVENT_CLOSED || e.ClosedAt > 0 || (e.Connection != nil && e.Connection.ClosedAt > 0) {
			delete(m.conns, e.Id)
		} else if e.Type == daemon.ConnectionEventType_CONNECTION_EVENT_UPDATE {
			if existing, ok := m.conns[e.Id]; ok {
				existing.UplinkTotal += e.UplinkDelta
				existing.DownlinkTotal += e.DownlinkDelta
			}
		} else if e.Connection != nil {
			m.conns[e.Id] = e.Connection
		}
	}
}
func (m *model) onLogs(l *daemon.Log) {
	if l.Reset_ {
		m.logs = nil
	}
	for _, x := range l.Messages {
		m.logs = append(m.logs, x.Message)
	}
	if len(m.logs) > 100 {
		excess := len(m.logs) - 100
		copy(m.logs, m.logs[excess:])
		clear(m.logs[100:])
		m.logs = m.logs[:100]
	}
}
func (m *model) onImport(v importMsg) {
	m.importBusy = false
	if v.err != nil {
		m.notice = "Import failed: " + v.err.Error()
		return
	}
	m.importing = false
	m.importKind = ""
	m.input = ""
	m.cfg.ConfPath = v.source
	m.exitLabel = exitFromConfig(m.cfgPath)
	if m.conn == nil {
		m.groups = offlineGroups(m.cfgPath)
		m.rebuildRows()
	}
	m.notice = "Import generated a sing-box config; reconnect to apply"
}
func (m *model) onAction(v actionMsg) {
	if v.err == nil && v.mode != "" {
		m.mode = v.mode
	}
	if v.apiRotated {
		if latest, err := config.Load(m.cfgPath); err == nil {
			m.cfg.API.Secret = latest.API.Secret
			m.cfg.API.URL = latest.API.URL
		}
	}
	if v.err != nil {
		m.notice = v.err.Error()
	} else {
		m.notice = v.text
	}
	m.exitLabel = exitFromConfig(m.cfgPath)
	if m.conn == nil {
		m.groups = offlineGroups(m.cfgPath)
		m.rebuildRows()
	}
}
func (m *model) onMouse(v tea.MouseMsg) tea.Cmd {
	if m.importBusy {
		return nil
	}
	m.hoverX, m.hoverY = v.X, v.Y
	if v.Action == tea.MouseActionPress {
		switch v.Button {
		case tea.MouseButtonLeft:
			return m.click(v.X, v.Y)
		case tea.MouseButtonRight:
			m.rightClick(v.X, v.Y)
		case tea.MouseButtonWheelDown:
			m.scrollBy(3)
		case tea.MouseButtonWheelUp:
			m.scrollBy(-3)
		}
	}
	return nil
}
func (m *model) onKey(v tea.KeyMsg) tea.Cmd {
	if m.policyEditing {
		return m.handlePolicyInput(v)
	}
	if m.configForm {
		return m.handleConfigFormInput(v)
	}
	if m.nodeEditor != nil {
		m.handleNodeFields(v)
		return nil
	}
	if m.importing {
		return m.handleImportInput(v)
	}
	if m.editIndex >= 0 {
		return m.handleInput(v)
	}
	switch v.String() {
	case "q", "ctrl+c":
		return tea.Quit
	case "esc":
		if m.page == aboutPage && m.aboutCopyright {
			m.aboutCopyright = false
			m.aboutScroll = 0
			return nil
		}
		m.menuRow, m.detailRow, m.configDetail = -1, -1, -1
		m.selectedConn = ""
		m.pendingDelete = ""
	case "tab":
		m.menuRow, m.detailRow = -1, -1
		m.page = (m.page + 1) % len(tabs)
		m.aboutCopyright, m.aboutScroll = false, 0
		m.syncDataVisibility()
	case "shift+tab":
		m.menuRow, m.detailRow = -1, -1
		m.page = (m.page + len(tabs) - 1) % len(tabs)
		m.aboutCopyright, m.aboutScroll = false, 0
		m.syncDataVisibility()
	case "1", "2", "3", "4", "5":
		m.menuRow, m.detailRow = -1, -1
		m.page = int(v.String()[0] - '1')
		m.aboutCopyright, m.aboutScroll = false, 0
		m.syncDataVisibility()
	case "j", "down":
		switch m.page {
		case aboutPage:
			m.aboutScroll++
		case settingsPage:
			m.settingsScroll++
			m.cfgCursor = min(len(m.cfgRows)-1, m.cfgCursor+1)
		case configPage:
			switch m.configDetail {
			case sourcesSection:
				m.moveSourceNode(1)
			case 2:
				m.groupCursor = min(len(automaticGroupTags)-1, m.groupCursor+1)
			case policySection:
				m.policyCursor = min(max(0, len(m.cfg.PolicyRules)-1), m.policyCursor+1)
			default:
				m.move(1)
			}
		default:
			m.move(1)
		}
	case "k", "up":
		switch m.page {
		case aboutPage:
			m.aboutScroll = max(0, m.aboutScroll-1)
		case settingsPage:
			m.cfgCursor = max(0, m.cfgCursor-1)
		case configPage:
			switch m.configDetail {
			case sourcesSection:
				m.moveSourceNode(-1)
			case 2:
				m.groupCursor = max(0, m.groupCursor-1)
			case policySection:
				m.policyCursor = max(0, m.policyCursor-1)
			default:
				m.move(-1)
			}
		default:
			m.move(-1)
		}
	case "enter":
		switch m.page {
		case settingsPage:
			return m.activateSetting(m.cfgCursor)
		case homePage:
			return m.selectCurrent()
		case configPage:
			switch m.configDetail {
			case sourcesSection:
				m.beginNodeEdit()
			case 2:
				m.editAutomaticGroup(m.groupCursor)
			case policySection:
				m.beginPolicyEdit(m.policyCursor)
			default:
				m.configDetail = 0
			}
		case aboutPage:
			m.aboutCopyright = !m.aboutCopyright
			m.aboutScroll = 0
		}
	case "s":
		if m.page == configPage {
			m.configDetail, m.detailScroll = sourcesSection, 0
		}
	case "p":
		if m.page == configPage {
			m.configDetail, m.groupCursor = 2, 0
		}
	case "c", " ":
		return m.toggleConnection()
	case "t":
		return m.testCurrent()
	case "u":
		return m.testAll()
	case "m":
		return m.cycleMode()
	case "g":
		return m.generate()
	case "a":
		if m.page == configPage && m.configDetail == policySection {
			m.beginPolicyEdit(-1)
		} else if m.page == configPage {
			m.importing = true
			m.importKind = "conf"
			m.input = ""
			m.notice = "Enter a Shadowrocket .conf URL or local path"
		}
	case "n":
		if m.page == configPage {
			m.importing = true
			m.importKind = "node"
			m.input = ""
			m.notice = "Add a node share link"
		}
	case "d":
		if m.page == configPage && m.configDetail == sourcesSection {
			return m.deleteSelectedNode()
		}
		if m.page == configPage && m.configDetail == policySection {
			return m.deletePolicyRule()
		}
	case "e":
		if m.page == configPage && m.configDetail == sourcesSection {
			m.beginNodeEdit()
			return nil
		}
		if m.page == configPage && m.configDetail == policySection {
			m.beginPolicyEdit(m.policyCursor)
			return nil
		}
		if m.page == configPage {
			return m.editConfig()
		}
	case "i":
		if m.page == homePage {
			m.detailRow = m.cursor
			m.menuRow = -1
		}
	}
	return nil
}
