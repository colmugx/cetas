///|
/// Public GitHub OAuth App client id for the GitHub Copilot subscription
/// provider.
///
/// Every published build carries this identity, so the release channel injects
/// it (`scripts/inject_copilot_identity.py`, secret
/// `CETAS_COPILOT_OAUTH_CLIENT_ID`) before `moon build` rather than committing
/// it here. A source checkout keeps the empty placeholder, and an empty id
/// offers no Copilot login because the device flow cannot complete without it.
pub const COPILOT_OAUTH_CLIENT_ID : String = ""
