use crate::dev::{
    developer_session::DeveloperSession,
    device_type::{DeveloperDeviceType::*, dev_url},
};
use rootcause::prelude::*;
use serde::Deserialize;

#[derive(Deserialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
pub struct DeveloperTeam {
    pub name: Option<String>,
    pub team_id: String,
    pub r#type: Option<String>,
    pub status: Option<String>,
    /// Slashplayed: the team's program memberships, for is_free only. Any value, so an answer of another shape
    /// can't fail listTeams, which every sign-in and renewal needs.
    pub memberships: Option<plist::Value>,
}

impl DeveloperTeam {
    /// Slashplayed: whether it's an Apple ID's free Personal Team, None when Apple's answer doesn't say. Both
    /// that and a paid individual's are of type "Individual"; the free one's only membership is Xcode's free
    /// provisioning program, by name (as AltSign tells them apart).
    pub fn is_free(&self) -> Option<bool> {
        match self.r#type.as_deref() {
            Some("Company/Organization") => return Some(false),
            Some("Individual") => {}
            _ => return None,
        }
        let names: Vec<_> = self
            .memberships
            .as_ref()?
            .as_array()?
            .iter()
            .filter_map(|m| m.as_dictionary()?.get("name")?.as_string())
            .collect();
        (!names.is_empty()).then(|| names.iter().all(|n| n.to_lowercase().contains("free")))
    }
}

#[cfg_attr(feature = "wasm", async_trait::async_trait(?Send))]
#[cfg_attr(not(feature = "wasm"), async_trait::async_trait)]
pub trait TeamsApi {
    fn developer_session(&mut self) -> &mut DeveloperSession;

    async fn list_teams(&mut self) -> Result<Vec<DeveloperTeam>, Report> {
        let response: Vec<DeveloperTeam> = self
            .developer_session()
            .send_dev_request(&dev_url("listTeams", Any), None, "teams")
            .await
            .context("Failed to list developer teams")?;

        Ok(response)
    }
}

impl TeamsApi for DeveloperSession {
    fn developer_session(&mut self) -> &mut DeveloperSession {
        self
    }
}
