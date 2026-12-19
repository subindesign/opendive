//! `session.create` wire helper: wraps a typed [`SessionCreate`] in the
//! protocol envelope and carries the accepted recipient set in its
//! `consent_recipients` field (the brain server reads it from the raw JSON).

use opendive_protocol::{ClientEnvelope, ClientEvent, SessionCreate};

/// The JSON text of one `session.create` envelope; `consent_recipients`
/// (the accepted recipient set) is stored in the typed [`SessionCreate`] field
/// when the struct does not already carry one, and is omitted when `None`
/// (the older wire shape). `Some(&[])` is sent as `"consent_recipients":[]`.
pub fn session_create_json(
    create: &SessionCreate,
    consent_recipients: Option<&[String]>,
) -> Result<String, serde_json::Error> {
    let mut create = create.clone();
    if create.consent_recipients.is_none() {
        create.consent_recipients = consent_recipients.map(|recipients| recipients.to_vec());
    }
    let envelope = ClientEnvelope::new(ClientEvent::SessionCreate(create));
    // The Value round-trip keeps the key order (and so the exact bytes) of
    // the JSON this helper emitted before `consent_recipients` was typed.
    serde_json::to_string(&serde_json::to_value(envelope)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn create() -> SessionCreate {
        SessionCreate {
            app: Some("OpenDive Linux".into()),
            version: Some("0.1.0".into()),
            mode: Some(opendive_protocol::Mode::DryRun),
            provider: Some("openai:gpt-6-luna".into()),
            ..SessionCreate::default()
        }
    }

    #[test]
    fn consent_recipients_are_a_list_in_session_create_data() {
        let json = session_create_json(
            &create(),
            Some(&["OpenAI".to_string(), "Google".to_string()]),
        )
        .expect("json");
        let value: Value = serde_json::from_str(&json).expect("value");
        assert_eq!(value["v"], 1);
        assert_eq!(value["type"], "session.create");
        assert_eq!(value["data"]["app"], "OpenDive Linux");
        assert_eq!(
            value["data"]["consent_recipients"],
            serde_json::json!(["OpenAI", "Google"])
        );
        // The protocol crate decodes the field into its typed SessionCreate.
        let envelope = ClientEnvelope::from_json(&json).expect("protocol envelope");
        let ClientEvent::SessionCreate(parsed) = envelope.message else {
            panic!("not session.create");
        };
        assert_eq!(parsed.provider.as_deref(), Some("openai:gpt-6-luna"));
        assert_eq!(
            parsed.consent_recipients,
            Some(vec!["OpenAI".to_string(), "Google".to_string()])
        );
    }

    #[test]
    fn the_field_is_omitted_without_consent_and_an_empty_set_is_still_sent() {
        let absent: Value =
            serde_json::from_str(&session_create_json(&create(), None).expect("json"))
                .expect("value");
        assert!(
            absent["data"].get("consent_recipients").is_none(),
            "older clients keep the old wire shape: {absent}"
        );
        let local: Value =
            serde_json::from_str(&session_create_json(&create(), Some(&[])).expect("json"))
                .expect("value");
        assert_eq!(
            local["data"]["consent_recipients"],
            serde_json::json!([]),
            "an accepted nothing-leaves set is present, not omitted"
        );
    }

    #[test]
    fn the_wire_bytes_are_unchanged_and_the_typed_field_is_honoured() {
        assert_eq!(
            session_create_json(&create(), None).expect("json"),
            r#"{"data":{"app":"OpenDive Linux","mode":"dry-run","provider":"openai:gpt-6-luna","version":"0.1.0"},"type":"session.create","v":1}"#
        );
        assert_eq!(
            session_create_json(&create(), Some(&["OpenAI".to_string()])).expect("json"),
            r#"{"data":{"app":"OpenDive Linux","consent_recipients":["OpenAI"],"mode":"dry-run","provider":"openai:gpt-6-luna","version":"0.1.0"},"type":"session.create","v":1}"#
        );
        assert_eq!(
            session_create_json(&create(), Some(&[])).expect("json"),
            r#"{"data":{"app":"OpenDive Linux","consent_recipients":[],"mode":"dry-run","provider":"openai:gpt-6-luna","version":"0.1.0"},"type":"session.create","v":1}"#
        );
        let typed = SessionCreate {
            consent_recipients: Some(vec!["Anthropic".into()]),
            ..create()
        };
        assert_eq!(
            session_create_json(&typed, None).expect("json"),
            r#"{"data":{"app":"OpenDive Linux","consent_recipients":["Anthropic"],"mode":"dry-run","provider":"openai:gpt-6-luna","version":"0.1.0"},"type":"session.create","v":1}"#
        );
    }
}
