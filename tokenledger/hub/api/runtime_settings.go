package api

import "errors"

// Independent rollback switches. Existing unprofiled tasks and legacy
// delivery remain under their original controls. Disconnection and access
// to existing private receipts remain possible during a pause.
const (
	runtimeSignupKey = "fleet.runtime_signup"
	runtimeRemoteKey = "fleet.runtime_remote"
	runtimeCloudKey  = "fleet.runtime_cloud"
)

func init() {
	for k, help := range map[string]string{
		runtimeSignupKey: "Tokenman single-account LivePage activation (existing bindings stay connected)",
		runtimeRemoteKey: "Third-party MCP connections and calls for cloud profiles (LivePage independent)",
		runtimeCloudKey:  "Execution of versioned cloud profiles (ordinary tasks and direct LivePage independent)",
	} {
		hubSettings[k] = hubSetting{def: "on", check: onOff(k, "on"), help: help}
	}
}

func (s *Server) runtimeRemoteOK(c runtimeConnection) bool {
	return c.ID == "livepage" || (s.settingOn(runtimeRemoteKey) && s.runtimeClientReady(c))
}
func (s *Server) runtimeEnabled(p runtimeProfile) error {
	if !s.settingOn(runtimeCloudKey) {
		return errors.New("cloud profile execution is paused")
	}
	if len(p.Tools) > 0 && !s.settingOn(runtimeRemoteKey) {
		for id := range p.Tools {
			if id != "livepage" {
				return errors.New("remote MCP is paused")
			}
		}
	}
	return nil
}
