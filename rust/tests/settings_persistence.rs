use std::fs;
use std::path::Path;
use std::process::Command;

use agy_core::config::{
    client_data_dir, load_settings, profile_gemini_dir, resolve_data_dir, save_settings,
    settings_file_path, AccountProfile, ClientSettings,
};
use agy_core::service::{AgyService, InitOptions};

#[test]
fn loads_alpha_channel_override_setting() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));
    fs::write(&path, r#"{"alphaChannelOverride":true,"themeMode":"dark"}"#).unwrap();

    let loaded = load_settings(Some(directory.path())).unwrap();
    assert!(loaded.alpha_channel_override);
    assert_eq!(loaded.theme_mode, "dark");
}

#[test]
fn preserves_alpha_channel_override_on_save_without_other_edits() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));
    let document = serde_json::json!({
        "alphaChannelOverride": true,
        "activeAccountId": "missing",
        "themeMode": "dark",
        "futureSetting": {"preserve": true},
    });
    fs::write(&path, document.to_string()).unwrap();

    let loaded = load_settings(Some(directory.path())).unwrap();
    save_settings(Some(directory.path()), &loaded, &loaded).unwrap();

    let saved: serde_json::Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    assert_eq!(saved, document);
}

#[test]
fn merges_stale_edits_from_distinct_processes() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));
    fs::write(&path, r#"{"futureSetting":{"preserve":true}}"#).unwrap();
    let test_binary = std::env::current_exe().unwrap();
    let mut processes = ["theme", "notifications"].map(|selection| {
        Command::new(&test_binary)
            .args(["--exact", "settings_writer_subprocess"])
            .env("AGY_SETTINGS_TEST_DIRECTORY", directory.path())
            .env("AGY_SETTINGS_TEST_EDIT", selection)
            .spawn()
            .unwrap()
    });
    for process in &mut processes {
        assert!(process.wait().unwrap().success());
    }

    let settings = load_settings(Some(directory.path())).unwrap();
    assert_eq!(settings.theme_mode, "dark");
    assert!(!settings.notify_task_complete);
    let saved: serde_json::Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    assert_eq!(saved["futureSetting"]["preserve"], true);
}

#[test]
fn settings_writer_subprocess() {
    let Some(directory) = std::env::var_os("AGY_SETTINGS_TEST_DIRECTORY") else {
        return;
    };
    let before = ClientSettings::default();
    let after = match std::env::var("AGY_SETTINGS_TEST_EDIT").as_deref() {
        Ok("theme") => ClientSettings {
            theme_mode: "dark".into(),
            ..before.clone()
        },
        Ok("notifications") => ClientSettings {
            notify_task_complete: false,
            ..before.clone()
        },
        _ => panic!("unknown test edit"),
    };
    save_settings(Some(Path::new(&directory)), &before, &after).unwrap();
}

#[test]
fn invalid_settings_survive_a_failed_save_byte_for_byte() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));
    for previous in [
        r#"{"futureSetting":true,"themeMode":"#,
        r#"[]"#,
        r#"{"themeMode":true}"#,
    ] {
        fs::write(&path, previous).unwrap();
        assert!(load_settings(Some(directory.path())).is_err());
        let before = ClientSettings::default();
        let after = ClientSettings {
            theme_mode: "dark".into(),
            ..before.clone()
        };
        assert!(save_settings(Some(directory.path()), &before, &after).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), previous);
    }
}

#[test]
fn deleting_a_recent_workspace_keeps_it_deleted_on_save_and_reload() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));
    fs::write(
        &path,
        r#"{"recentWorkspaces":["file:///a","file:///b","file:///c"]}"#,
    )
    .unwrap();

    let before = ClientSettings {
        recent_workspaces: vec![
            "file:///a".to_string(),
            "file:///b".to_string(),
            "file:///c".to_string(),
        ],
        ..ClientSettings::default()
    };
    let after = ClientSettings {
        recent_workspaces: vec!["file:///a".to_string(), "file:///c".to_string()],
        ..before.clone()
    };

    let saved = save_settings(Some(directory.path()), &before, &after).unwrap();
    assert_eq!(saved.recent_workspaces, vec!["file:///a", "file:///c"]);
    let reloaded = load_settings(Some(directory.path())).unwrap();
    assert_eq!(reloaded.recent_workspaces, vec!["file:///a", "file:///c"]);

    // Deleting a stale item while another writer concurrently prepended a new workspace
    // must keep the deleted item removed while preserving the concurrent disk addition.
    fs::write(
        &path,
        r#"{"recentWorkspaces":["file:///d","file:///a","file:///c"]}"#,
    )
    .unwrap();
    let stale_before = reloaded;
    let delete_a = ClientSettings {
        recent_workspaces: vec!["file:///c".to_string()],
        ..stale_before.clone()
    };
    let saved = save_settings(Some(directory.path()), &stale_before, &delete_a).unwrap();
    assert_eq!(saved.recent_workspaces, vec!["file:///d", "file:///c"]);
    let reloaded = load_settings(Some(directory.path())).unwrap();
    assert_eq!(reloaded.recent_workspaces, vec!["file:///d", "file:///c"]);
}

#[test]
fn clearing_all_recent_workspaces_keeps_list_empty() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));
    fs::write(&path, r#"{"recentWorkspaces":["file:///a","file:///b"]}"#).unwrap();

    let before = ClientSettings {
        recent_workspaces: vec!["file:///a".to_string(), "file:///b".to_string()],
        ..ClientSettings::default()
    };
    let after = ClientSettings {
        recent_workspaces: Vec::new(),
        ..before.clone()
    };

    let saved = save_settings(Some(directory.path()), &before, &after).unwrap();
    assert!(saved.recent_workspaces.is_empty());
    let reloaded = load_settings(Some(directory.path())).unwrap();
    assert!(reloaded.recent_workspaces.is_empty());
    let raw: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(raw["recentWorkspaces"], serde_json::json!([]));
}

#[test]
fn concurrent_recent_workspace_addition_is_preserved_alongside_local_addition() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));

    // Basic concurrent addition alongside a local addition.
    fs::write(
        &path,
        r#"{"recentWorkspaces":["file:///other","file:///shared"]}"#,
    )
    .unwrap();
    let before = ClientSettings {
        recent_workspaces: vec!["file:///shared".to_string()],
        ..ClientSettings::default()
    };
    let after = ClientSettings {
        recent_workspaces: vec!["file:///local".to_string(), "file:///shared".to_string()],
        ..before.clone()
    };
    let saved = save_settings(Some(directory.path()), &before, &after).unwrap();
    assert_eq!(
        saved.recent_workspaces,
        vec!["file:///local", "file:///other", "file:///shared"]
    );
    assert_eq!(
        load_settings(Some(directory.path())).unwrap().recent_workspaces,
        saved.recent_workspaces
    );

    // At the 12-item cap, concurrent disk addition (whether prepended or appended)
    // must not be dropped when merging with a 12-item local addition.
    let initial: Vec<String> = (0..12).map(|i| format!("file:///w{i}")).collect();
    let mut disk_prepended = vec!["file:///new_from_other".to_string()];
    disk_prepended.extend(initial.iter().take(11).cloned());
    let mut local_prepended = vec!["file:///new_local".to_string()];
    local_prepended.extend(initial.iter().take(11).cloned());

    fs::write(
        &path,
        serde_json::json!({ "recentWorkspaces": disk_prepended }).to_string(),
    )
    .unwrap();
    let full_before = ClientSettings {
        recent_workspaces: initial.clone(),
        ..ClientSettings::default()
    };
    let full_after = ClientSettings {
        recent_workspaces: local_prepended.clone(),
        ..full_before.clone()
    };
    let saved_full = save_settings(Some(directory.path()), &full_before, &full_after).unwrap();
    assert_eq!(saved_full.recent_workspaces.len(), 12);
    assert_eq!(
        &saved_full.recent_workspaces[..2],
        ["file:///new_local", "file:///new_from_other"]
    );
    assert_eq!(
        load_settings(Some(directory.path())).unwrap().recent_workspaces,
        saved_full.recent_workspaces
    );

    let mut disk_appended: Vec<String> = initial.iter().take(11).cloned().collect();
    disk_appended.push("file:///new_from_other_tail".to_string());
    fs::write(
        &path,
        serde_json::json!({ "recentWorkspaces": disk_appended }).to_string(),
    )
    .unwrap();
    let saved_tail = save_settings(Some(directory.path()), &full_before, &full_after).unwrap();
    assert_eq!(saved_tail.recent_workspaces.len(), 12);
    assert!(saved_tail
        .recent_workspaces
        .contains(&"file:///new_local".to_string()));
    assert!(saved_tail
        .recent_workspaces
        .contains(&"file:///new_from_other_tail".to_string()));
    assert_eq!(
        load_settings(Some(directory.path())).unwrap().recent_workspaces,
        saved_tail.recent_workspaces
    );
}

#[test]
fn blank_data_dir_normalizes_to_default_settings_path() {
    let default_dir = client_data_dir();
    let default_path = settings_file_path(None);
    assert_eq!(resolve_data_dir(None), default_dir);
    assert_eq!(resolve_data_dir(Some(Path::new(""))), default_dir);
    assert_eq!(resolve_data_dir(Some(Path::new("   "))), default_dir);
    assert_eq!(settings_file_path(Some(Path::new(""))), default_path);
    assert_eq!(settings_file_path(Some(Path::new("   "))), default_path);
    assert_eq!(
        profile_gemini_dir(Some(Path::new("   ")), "p1"),
        profile_gemini_dir(None, "p1")
    );
}

fn check_blank_data_dir_init(service: &AgyService, data_dir: Option<&Path>) {
    for raw in ["", "   "] {
        let loaded = service
            .init(InitOptions {
                data_dir: Some(raw.to_string()),
            })
            .unwrap();
        assert_eq!(service.read_settings().unwrap().theme_mode, loaded.theme_mode);
    }
    assert_eq!(
        agy_core::diag_log::current_log_path(),
        Some(resolve_data_dir(data_dir).join("logs").join("agy_client.log")),
    );
    let current = service.get_settings();
    let updated = ClientSettings {
        theme_mode: "dark".to_string(),
        ..current.clone()
    };
    let saved = service.save_settings(Some(current), updated).unwrap();
    assert_eq!(saved.theme_mode, "dark");
    assert_eq!(load_settings(data_dir).unwrap().theme_mode, "dark");
}

#[test]
fn service_init_with_blank_data_dir_avoids_relative_path_failure() {
    if let Some(isolated_home) = std::env::var_os("AGY_INIT_BLANK_CONFIG_HOME") {
        let isolated_home = Path::new(&isolated_home);
        let injected_dir = isolated_home.join("injected");
        let service = AgyService::new_with_data_dir(injected_dir.clone());
        check_blank_data_dir_init(&service, Some(&injected_dir));

        #[cfg(unix)]
        {
            let default_settings = settings_file_path(None);
            assert!(
                default_settings.starts_with(isolated_home),
                "default settings escaped the subprocess home: {default_settings:?}"
            );
            let service = AgyService::new().unwrap();
            check_blank_data_dir_init(&service, None);
        }
        return;
    }

    let cwd_dir = tempfile::tempdir().unwrap();
    fs::write(cwd_dir.path().join("client_settings.json"), "{corrupt").unwrap();
    #[cfg(unix)]
    {
        let spaces_dir = cwd_dir.path().join("   ");
        fs::create_dir_all(&spaces_dir).unwrap();
        fs::write(spaces_dir.join("client_settings.json"), "{corrupt").unwrap();
    }

    let config_home = tempfile::tempdir().unwrap();
    let status = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "service_init_with_blank_data_dir_avoids_relative_path_failure",
        ])
        .current_dir(cwd_dir.path())
        .env("AGY_INIT_BLANK_CONFIG_HOME", config_home.path())
        .env("XDG_CONFIG_HOME", config_home.path())
        .env("HOME", config_home.path())
        .status()
        .unwrap();
    assert!(status.success());
}

#[test]
fn failed_init_preserves_prior_valid_data_dir_and_settings() {
    let default_dir = tempfile::tempdir().unwrap();
    let valid_dir = tempfile::tempdir().unwrap();
    let corrupt_dir = tempfile::tempdir().unwrap();
    let valid_path = settings_file_path(Some(valid_dir.path()));
    let corrupt_path = settings_file_path(Some(corrupt_dir.path()));

    fs::write(
        &valid_path,
        r#"{"themeMode":"dark","recentWorkspaces":["file:///valid"]}"#,
    )
    .unwrap();
    fs::create_dir(&corrupt_path).unwrap();

    let service = AgyService::new_with_data_dir(default_dir.path().to_path_buf());
    let initial = service
        .init(InitOptions {
            data_dir: Some(valid_dir.path().to_string_lossy().into_owned()),
        })
        .unwrap();
    assert_eq!(initial.theme_mode, "dark");
    assert_eq!(initial.recent_workspaces, vec!["file:///valid"]);

    assert!(service
        .init(InitOptions {
            data_dir: Some(corrupt_dir.path().to_string_lossy().into_owned()),
        })
        .is_err());

    assert_eq!(service.get_settings().theme_mode, "dark");
    assert_eq!(service.get_settings().recent_workspaces, vec!["file:///valid"]);

    fs::write(
        &valid_path,
        r#"{"themeMode":"light","recentWorkspaces":["file:///valid","file:///updated"]}"#,
    )
    .unwrap();
    let reloaded = service.read_settings().unwrap();
    assert_eq!(reloaded.theme_mode, "light");
    assert_eq!(
        reloaded.recent_workspaces,
        vec!["file:///valid", "file:///updated"]
    );

    let updated = ClientSettings {
        notify_sound: true,
        ..reloaded.clone()
    };
    service.save_settings(Some(reloaded), updated).unwrap();
    assert!(load_settings(Some(valid_dir.path())).unwrap().notify_sound);
    assert!(corrupt_path.is_dir());
}

#[test]
fn omitted_auto_start_server_defaults_to_true() {
    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));
    fs::write(&path, r#"{"themeMode":"dark"}"#).unwrap();

    let loaded = load_settings(Some(directory.path())).unwrap();
    assert!(loaded.auto_start_server);
    assert_eq!(loaded.theme_mode, "dark");

    let saved = save_settings(
        Some(directory.path()),
        &loaded,
        &ClientSettings {
            notify_sound: true,
            ..loaded.clone()
        },
    )
    .unwrap();
    assert!(saved.auto_start_server);

    fs::write(&path, r#"{"autoStartServer":false}"#).unwrap();
    assert!(!load_settings(Some(directory.path())).unwrap().auto_start_server);
}

#[test]
fn merge_accounts_preserves_reorder_and_concurrent_additions() {
    let account = |id: &str, label: &str| AccountProfile {
        id: id.to_string(),
        app_data_dir: format!("dir_{id}"),
        email: format!("{id}@example.com"),
        user_name: format!("User {id}"),
        plan_name: "Pro".to_string(),
        is_pro: true,
        label: label.to_string(),
        isolated: true,
        shared_quota_subscription: false,
    };

    let a = account("a", "Alpha");
    let b = account("b", "Beta");
    let c = account("c", "Gamma");

    let directory = tempfile::tempdir().unwrap();
    let path = settings_file_path(Some(directory.path()));

    // Pure reorder [a, b] -> [b, a] is preserved.
    let before = ClientSettings {
        accounts: vec![a.clone(), b.clone()],
        ..ClientSettings::default()
    };
    fs::write(
        &path,
        serde_json::json!({ "accounts": [&a, &b] }).to_string(),
    )
    .unwrap();
    let after_reorder = ClientSettings {
        accounts: vec![b.clone(), a.clone()],
        ..before.clone()
    };
    let saved = save_settings(Some(directory.path()), &before, &after_reorder).unwrap();
    let ids: Vec<&str> = saved.accounts.iter().map(|acc| acc.id.as_str()).collect();
    assert_eq!(ids, vec!["b", "a"]);
    let reloaded_ids: Vec<String> = load_settings(Some(directory.path()))
        .unwrap()
        .accounts
        .into_iter()
        .map(|acc| acc.id)
        .collect();
    assert_eq!(reloaded_ids, vec!["b", "a"]);

    // Reorder [a, b] -> [b, a] while disk concurrently added [c] preserves [b, a, c].
    fs::write(
        &path,
        serde_json::json!({ "accounts": [&a, &b, &c] }).to_string(),
    )
    .unwrap();
    let saved = save_settings(Some(directory.path()), &before, &after_reorder).unwrap();
    let ids: Vec<&str> = saved.accounts.iter().map(|acc| acc.id.as_str()).collect();
    assert_eq!(ids, vec!["b", "a", "c"]);

    // When disk concurrently reordered [b, a] and local only edited a.label without reordering,
    // keep disk's [b, a] order while applying the field edit to a.
    let a_edited = account("a", "Alpha Edited");
    fs::write(
        &path,
        serde_json::json!({ "accounts": [&b, &a] }).to_string(),
    )
    .unwrap();
    let after_edit_only = ClientSettings {
        accounts: vec![a_edited.clone(), b.clone()],
        ..before.clone()
    };
    let saved = save_settings(Some(directory.path()), &before, &after_edit_only).unwrap();
    let ids: Vec<&str> = saved.accounts.iter().map(|acc| acc.id.as_str()).collect();
    assert_eq!(ids, vec!["b", "a"]);
    assert_eq!(saved.accounts[1].label, "Alpha Edited");

    // Reorder [a, b, c] -> [c, a, b] while disk concurrently deleted b respects deletion: [c, a].
    let before_three = ClientSettings {
        accounts: vec![a.clone(), b.clone(), c.clone()],
        ..ClientSettings::default()
    };
    fs::write(
        &path,
        serde_json::json!({ "accounts": [&a, &c] }).to_string(),
    )
    .unwrap();
    let after_three_reordered = ClientSettings {
        accounts: vec![c.clone(), a.clone(), b],
        ..before_three.clone()
    };
    let saved = save_settings(
        Some(directory.path()),
        &before_three,
        &after_three_reordered,
    )
    .unwrap();
    let ids: Vec<&str> = saved.accounts.iter().map(|acc| acc.id.as_str()).collect();
    assert_eq!(ids, vec!["c", "a"]);
}

#[test]
fn concurrent_load_and_save_settings_stay_consistent_under_locks() {
    let directory = tempfile::tempdir().unwrap();
    let dir_path = directory.path().to_path_buf();
    let initial = ClientSettings {
        theme_mode: "light".to_string(),
        ..ClientSettings::default()
    };
    save_settings(Some(&dir_path), &ClientSettings::default(), &initial).unwrap();

    std::thread::scope(|scope| {
        let writer_dir = dir_path.clone();
        scope.spawn(move || {
            let mut prev = initial;
            for i in 0..25 {
                let next = ClientSettings {
                    recent_workspaces: vec![format!("file:///ws/{i}")],
                    ..prev.clone()
                };
                prev = save_settings(Some(&writer_dir), &prev, &next).unwrap();
            }
        });
        for _ in 0..2 {
            let reader_dir = dir_path.clone();
            scope.spawn(move || {
                for _ in 0..40 {
                    let loaded = load_settings(Some(&reader_dir)).unwrap();
                    assert_eq!(loaded.theme_mode, "light");
                }
            });
        }
    });
}

#[test]
fn corrupt_settings_are_moved_aside_and_defaults_load() {
    let default_json = serde_json::to_value(ClientSettings::default()).unwrap();
    for raw in [r#"{corrupt"#, r#"{"themeMode":true}"#] {
        let directory = tempfile::tempdir().unwrap();
        let path = settings_file_path(Some(directory.path()));
        fs::write(&path, raw).unwrap();

        let service = AgyService::new_with_data_dir(directory.path().to_path_buf());
        let loaded = service
            .init(InitOptions {
                data_dir: Some(directory.path().to_string_lossy().into_owned()),
            })
            .unwrap();

        assert_eq!(serde_json::to_value(&loaded).unwrap(), default_json);
        assert!(
            !path.exists(),
            "corrupt client_settings.json should have been moved aside"
        );

        let backups: Vec<_> = fs::read_dir(directory.path())
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with("client_settings.json.corrupt-")
            })
            .collect();
        assert_eq!(backups.len(), 1, "expected one corrupt backup file");
        assert_eq!(fs::read_to_string(backups[0].path()).unwrap(), raw);

        let status = service.get_status();
        assert_eq!(status.state, "stopped");
        let warning = status
            .last_error
            .expect("expected recovery warning in status.last_error");
        assert!(
            warning.contains(".corrupt-"),
            "unexpected warning message: {warning}"
        );
        assert!(
            service
                .get_logs()
                .iter()
                .any(|line| line.contains(".corrupt-")),
            "expected recovery warning in service logs"
        );

        let updated = ClientSettings {
            theme_mode: "dark".to_string(),
            ..loaded
        };
        let saved = service.save_settings(None, updated).unwrap();
        assert_eq!(saved.theme_mode, "dark");
        assert_eq!(load_settings(Some(directory.path())).unwrap().theme_mode, "dark");
    }
}

#[cfg(unix)]
#[test]
fn init_does_not_rename_corrupt_settings_symlink() {
    use std::os::unix::fs::symlink;

    let directory = tempfile::tempdir().unwrap();
    let target_dir = tempfile::tempdir().unwrap();
    let target = target_dir.path().join("dotfile_settings.json");
    fs::write(&target, "{corrupt").unwrap();

    let path = settings_file_path(Some(directory.path()));
    symlink(&target, &path).unwrap();

    let service = AgyService::new_with_data_dir(directory.path().to_path_buf());
    assert!(service
        .init(InitOptions {
            data_dir: Some(directory.path().to_string_lossy().into_owned()),
        })
        .is_err());

    assert!(fs::symlink_metadata(&path).unwrap().file_type().is_symlink());
    assert_eq!(fs::read_to_string(&target).unwrap(), "{corrupt");
    let backups: Vec<_> = fs::read_dir(directory.path())
        .unwrap()
        .filter_map(Result::ok)
        .filter(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with("client_settings.json.corrupt-")
        })
        .collect();
    assert!(backups.is_empty());
}
