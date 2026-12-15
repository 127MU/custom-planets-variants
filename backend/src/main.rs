#![cfg_attr(all(windows, not(test)), windows_subsystem = "windows")]
mod diagnostics;
mod platform;
use anyhow::{Context, Result, bail, ensure};
use cpv_core::*;
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, BufRead, Write},
    net::TcpListener,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

fn now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

fn validate_inventory_preview(plan: &Value) -> Result<()> {
    ensure!(
        serde_json::to_vec_pretty(plan)?.len() <= 65536,
        "Inventory plan exceeds 64 KiB"
    );
    fn records<'a>(value: &'a Value, name: &str) -> Result<&'a Vec<Value>> {
        value
            .as_array()
            .filter(|rows| rows.len() <= 128)
            .with_context(|| format!("无效或过多的条目 / Invalid or excessive entries: {name}"))
    }
    fn id(value: &Value) -> Result<u32> {
        value
            .as_u64()
            .and_then(|n| u32::try_from(n).ok())
            .context("Invalid mix ID")
    }
    ensure!(plan["enabled"].is_boolean(), "Invalid inventory switch");
    if let Some(value) = plan.get("unlockAllWeapons") {
        ensure!(value.is_boolean(), "Invalid unlock-all-weapons switch");
    }
    if let Some(value) = plan.get("unlockAllStratagems") {
        ensure!(value.is_boolean(), "Invalid unlock-all-stratagems switch");
    }
    if let Some(value) = plan.get("unlockEverything") {
        ensure!(value.is_boolean(), "Invalid unlock-everything switch");
    }
    if let Some(categories) = plan.get("previewCategories") {
        let rows = records(categories, "previewCategories")?;
        ensure!(
            rows.len() <= 9 && rows.iter().all(|row|
                matches!(row.as_u64(), Some(0 | 2 | 3 | 4 | 5 | 7 | 8 | 9 | 23))),
            "Invalid armory preview category"
        );
    }
    if let Some(weapons) = plan.get("attachmentUnlockWeapons") {
        for weapon in records(weapons, "attachmentUnlockWeapons")? {
            ensure!(id(weapon)? != 0, "Invalid attachment weapon mix ID");
        }
    }
    for row in records(&plan["items"], "items")? {
        ensure!(id(&row["mixId"])? != 0, "Invalid item mix ID");
        ensure!(
            row["amount"] == 1 && row["isDiscovered"].is_boolean(),
            "Invalid item preview"
        );
    }
    for row in records(&plan["customization"], "customization")? {
        ensure!(id(&row["mixId32"])? != 0, "Invalid customization mix ID");
        id(&row["index"])?;
        id(&row["activeIndex"])?;
        for (key, count) in [("slots", 8), ("modes", 4)] {
            let values = records(&row[key], key)?;
            ensure!(values.len() == count, "Invalid customization array: {key}");
            for value in values {
                id(value)?;
            }
        }
    }
    if let Some(changes) = plan.get("attachmentChanges") {
        for row in records(changes, "attachmentChanges")? {
            ensure!(id(&row["weapon"])? != 0, "Invalid weapon mix ID");
            let from = id(&row["from"])?;
            let to = id(&row["to"])?;
            ensure!(
                from != 0 && to != 0 && from != to,
                "Invalid attachment replacement"
            );
        }
    }
    Ok(())
}

fn armory_weapon_catalog(catalog: &Value) -> Result<Vec<(u32, String, String)>> {
    let rows = catalog["weapons"]
        .as_array()
        .context("Missing weapon catalog")?;
    Ok(rows
        .iter()
        .filter_map(|row| {
            let kind = row["kind"].as_str()?;
            let id = u32::try_from(row["id"].as_u64()?).ok()?;
            if id == 0 || !matches!(kind, "primary" | "secondary" | "throwable") {
                return None;
            }
            let model = row["code"]
                .as_str()
                .filter(|code| !code.is_empty())
                .or_else(|| row["name"].as_str())
                .unwrap_or_default();
            Some((id, kind.to_owned(), model.to_owned()))
        })
        .collect())
}

fn steam_option_path(path: &Path) -> String {
    // Steam 不解析 `\\?\` verbatim 前缀：带前缀的启动项会被它当成非路径参数。
    // 配置目录以 verbatim 形式传入时就会生成这种启动项（issue #1）。
    let text = path.to_string_lossy().into_owned();
    let plain = match text.strip_prefix("\\\\?\\") {
        Some(rest) if rest.as_bytes().get(1) == Some(&b':') => rest,
        _ => return text,
    };
    // 只剥离普通盘符短路径；长路径仍需要 verbatim 前缀才能打开文件。
    if plain.len() < 200 {
        plain.to_string()
    } else {
        text
    }
}
fn validate_appearance_setting(key: &str, value: &Value) -> Result<()> {
    let valid = match key {
        "colorSource" => matches!(value.as_str(), Some("preset" | "custom" | "wallpaper")),
        "palette" => matches!(
            value.as_str(),
            Some("expressive" | "tonalSpot" | "vibrant" | "fidelity" | "monochrome")
        ),
        "customColor" => value.as_str().is_some_and(|hex| {
            hex.len() == 7
                && hex.starts_with('#')
                && hex[1..].bytes().all(|byte| byte.is_ascii_hexdigit())
        }),
        "wallpaperOpacity" | "customColorOpacity" => {
            value.as_f64().is_some_and(|n| (0.0..=1.0).contains(&n))
        }
        "backgroundBrightness" => value.as_f64().is_some_and(|n| (0.3..=1.5).contains(&n)),
        "backgroundBlur" => value.as_f64().is_some_and(|n| (0.0..=30.0).contains(&n)),
        "backgroundOverlay" => value.as_f64().is_some_and(|n| (0.0..=0.8).contains(&n)),
        "backgroundX" | "backgroundY" => value.as_f64().is_some_and(|n| (-1.0..=1.0).contains(&n)),
        "textScale" => value.as_f64().is_some_and(|n| (0.85..=1.3).contains(&n)),
        "backgroundFit" => matches!(value.as_str(), Some("cover" | "contain" | "fill")),
        "backgroundOverlayColor" => value.as_str().is_some_and(|s| s.len() == 7 && s.starts_with('#') && s[1..].bytes().all(|b| b.is_ascii_hexdigit())),
        "density" => matches!(value.as_str(), Some("compact" | "normal" | "comfortable")),
        "animations" | "pauseVideoMinimized" | "pauseVideoGame" | "scheduledTheme" | "sidebarCollapsed" => value.is_boolean(),
        "dayHour" | "nightHour" => value.as_u64().is_some_and(|n| n <= 23),
        "themePresets" => value.as_array().is_some_and(|v| v.len() <= 24 && v.iter().all(|p| {
            p["name"].as_str().is_some_and(|s| !s.trim().is_empty() && s.chars().count() <= 40)
            && p["appearance"].as_object().is_some_and(|a| a.len() <= 30 && a.iter().all(|(k,v)| {
                match k.as_str() {
                    "theme" => matches!(v.as_str(), Some("light" | "dark" | "system")),
                    "accent" => v.as_u64().is_some_and(|n| n <= 3),
                    "material" => matches!(v.as_str(), Some("solid" | "frosted")),
                    "opacity" => v.as_f64().is_some_and(|n| (0.2..=1.0).contains(&n)),
                    "backgroundImage" | "backgroundVideo" | "backgroundVideoPreview" =>
                        v.is_null() || v.as_str().is_some_and(|s| s.len() <= 32768),
                    "themePresets" => false,
                    _ => validate_appearance_setting(k,v).is_ok(),
                }
            }))
        })),
        "cardImages" => value.as_object().is_some_and(|images| {
            images.iter().all(|(id, image)| {
                id.parse::<u32>().is_ok()
                    && image
                        .as_str()
                        .is_some_and(|path| !path.is_empty() && path.len() <= 32768)
            })
        }),
        _ => false,
    };
    ensure!(valid, "Invalid appearance setting: {key}");
    Ok(())
}

struct Host {
    profile: PathBuf,
    _profile_lock: fs::File,
    settings: Value,
    targets: Value,
    child: Option<Child>,
    job: Option<platform::Job>,
    session: f64,
    preparing: bool,
    status: String,
    catalog: Value,
    catalog_stamp: Option<SystemTime>,
    planet_stamp: Option<SystemTime>,
}
impl Host {
    fn new(profile: PathBuf) -> Result<Self> {
        fs::create_dir_all(&profile)?;
        let mut options = fs::OpenOptions::new();
        options.read(true).write(true).create(true);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            options.share_mode(0);
        }
        let profile_lock = options.open(profile.join("cpv-core.lock")).map_err(|e| {
            anyhow::anyhow!("配置目录已被使用或不可写 / Profile in use or not writable: {e}")
        })?;
        let settings_path = profile.join("cpv-settings.json");
        let mut settings = if settings_path.exists() {
            read_json(&settings_path)?
        } else {
            json!({"language":"zh","theme":"light","material":"frosted","opacity":0.76,"accent":0,"useSystemProxy":false})
        };
        if settings.is_object() && std::env::var("CPV_DIAGNOSTICS").ok().as_deref() == Some("1") {
            settings["diagnostics"] = json!(true);
        }
        ensure!(
            settings.is_object(),
            "设置文件无效，原文件已保留 / Invalid settings document; original file retained"
        );
        if let Some(v) = settings.get("language") {
            ensure!(v == "zh" || v == "en" || v == "system", "Invalid language setting");
        }
        if let Some(v) = settings.get("theme") {
            ensure!(
                v == "light" || v == "dark" || v == "system",
                "Invalid theme setting"
            );
        }
        if let Some(v) = settings.get("material") {
            ensure!(
                v == "solid" || v == "frosted" || v == "liquid",
                "Invalid material setting"
            );
        }
        if settings["material"] == "liquid" {
            settings["material"] = json!("frosted");
        }
        if let Some(v) = settings.get("opacity") {
            ensure!(
                v.as_f64().is_some_and(|n| (0.2..=1.).contains(&n)),
                "Invalid opacity setting"
            );
        }
        if let Some(v) = settings.get("accent") {
            integer(v, 0, 3)?;
        }
        if let Some(v) = settings.get("useSystemProxy") {
            ensure!(v.is_boolean(), "Invalid proxy setting");
        }
        if let Some(v) = settings.get("runtime") {
            ensure!(v.is_string(), "Invalid runtime setting");
        }
        if let Some(v) = settings.get("diagnostics") {
            ensure!(v.is_boolean(), "Invalid diagnostics setting");
        }
        for key in ["backgroundImage", "backgroundVideo", "backgroundVideoPreview"] {
            if let Some(v) = settings.get(key) {
                ensure!(v.is_null() || v.is_string(), "Invalid background path");
            }
        }
        for key in [
            "colorSource",
            "palette",
            "customColor",
            "cardImages",
            "wallpaperOpacity",
            "customColorOpacity",
            "backgroundBrightness", "backgroundBlur", "backgroundOverlay", "backgroundX", "backgroundY",
            "backgroundFit", "backgroundOverlayColor", "textScale", "density", "animations",
            "pauseVideoMinimized", "pauseVideoGame", "scheduledTheme", "sidebarCollapsed", "dayHour", "nightHour", "themePresets",
        ] {
            if let Some(value) = settings.get(key) {
                validate_appearance_setting(key, value)?;
            }
        }
        let path = profile.join("war-targets.json");
        let targets = if path.exists() {
            import_document(read_json(&path)?)?
        } else {
            json!([])
        };
        let catalog = catalog(&profile)?;
        Ok(Self {
            profile,
            _profile_lock: profile_lock,
            settings,
            targets,
            child: None,
            job: None,
            session: 0.,
            preparing: false,
            status: "就绪 / Ready".into(),
            catalog,
            catalog_stamp: None,
            planet_stamp: None,
        })
    }
    fn root(&self) -> PathBuf {
        self.profile.join("war-proxy")
    }
    fn cert(&self) -> PathBuf {
        self.root().join("ca/mitmproxy-ca-cert.cer")
    }
    fn persist(&mut self, targets: Value) -> Result<Value> {
        let validated = validate_targets(&targets)?;
        let path = self.profile.join("war-targets.json");
        if path.exists() {
            atomic_write(
                &self.profile.join("war-targets.backup.json"),
                &fs::read(&path)?,
            )?;
        }
        write_json(&path, &json!({"schema":2,"targets":validated}))?;
        self.targets = validated;
        if self.child.is_some() && !self.preparing {
            self.plan(false)?;
        }
        self.status =
            "方案已保存，等待游戏刷新战况 / Saved; waiting for game status refresh".into();
        Ok(self.targets.clone())
    }
    fn plan(&self, prepare: bool) -> Result<()> {
        write_json(
            &self.root().join("plan.json"),
            &json!({
                "schema":2,
                "targets":if prepare {json!([])}else{self.targets.clone()},
                "options":{
                    "openDormantPlanets":self.settings["openDormantPlanets"].as_bool().unwrap_or(false),
                    "dormantOwner":self.settings["dormantOwner"].as_i64().unwrap_or(1),
                    "dormantRace":self.settings["dormantRace"].as_i64().unwrap_or(3),
                    "trialStratagems":self.settings["trialStratagems"].clone(),
                    "trialsPlanet":self.settings["trialsPlanet"].as_i64().unwrap_or(0),
                },
                "health_path":self.root().join("health.json")
            }),
        )
    }
    fn runtime(&self) -> Result<PathBuf> {
        let bin = std::env::current_exe()?
            .parent()
            .unwrap()
            .join("mitmproxy/python.exe");
        let p = self.settings["runtime"]
            .as_str()
            .map(PathBuf::from)
            .unwrap_or(bin);
        ensure!(
            p.is_file() && p.with_file_name("proxy_main.py").is_file(),
            "代理运行时不完整，请选择配套 python.exe / Proxy runtime missing"
        );
        Ok(p)
    }
    fn start(&mut self, prepare: bool) -> Result<Value> {
        self.poll()?;
        ensure!(
            self.child.is_none(),
            "请先停止当前代理 / Stop the active proxy first"
        );
        let runtime = self.runtime()?;
        let root = self.root();
        fs::create_dir_all(root.join("tmp"))?;
        fs::create_dir_all(root.join("ca"))?;
        // An exclusive file handle prevents independent frontends from sharing a live profile.
        let probe = TcpListener::bind(("127.0.0.1", 0))?;
        let port = probe.local_addr()?.port();
        drop(probe);
        let addon = std::env::var_os("CPV_ADDON_FILE")
            .map(PathBuf::from)
            .unwrap_or(
                std::env::current_exe()?
                    .parent()
                    .context("Missing application directory")?
                    .join("proxy/war_status_addon.py"),
            );
        let addon = verified_addon(&addon)?;
        atomic_write(&root.join("addon.py"), &addon)?;
        self.plan(prepare)?;
        for name in ["health.json", "stop.request", "steam-proxy.ini"] {
            let _ = fs::remove_file(root.join(name));
        }
        let mode = if !prepare && self.settings["useSystemProxy"] == true {
            platform::upstream()?
                .map(|p| format!("upstream:{p}@127.0.0.1:{port}"))
                .unwrap_or(format!("regular@127.0.0.1:{port}"))
        } else {
            format!("regular@127.0.0.1:{port}")
        };
        let mut c = Command::new(&runtime);
        c.args(["-I"])
            .arg(runtime.with_file_name("proxy_main.py"))
            .args([
                "--mode",
                &mode,
                "--allow-hosts",
                r"^api\.live\.prod\.thehelldiversgame\.com(:443)?$",
                "--set",
            ])
            .arg(format!("confdir={}", root.join("ca").display()))
            .args([
                "--set",
                "flow_detail=0",
                "--set",
                "connection_strategy=lazy",
                "--set",
                "upstream_cert=false",
                "--set",
                "http2=false",
                "--quiet",
                "-s",
            ])
            .arg(root.join("addon.py"));
        c.current_dir(&root)
            .env("CPV_WAR_PLAN", root.join("plan.json"))
            .env("CPV_PREPARE_CA", if prepare { "1" } else { "0" })
            .env("TEMP", root.join("tmp"))
            .env("TMP", root.join("tmp"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        if !prepare {
            let catalog: Value =
                serde_json::from_str(include_str!("../../ui/assets/armory_catalog.json"))?;
            let licenses = catalog["stratagemLicenses"]
                .as_array()
                .context("Missing stratagem licenses")?;
            // Released stratagem ids are unlocked even when the item catalog
            // has no licence row for them (e.g. the Vulture series).
            let stratagems: Vec<Value> = catalog["stratagemReference"]["live"]
                .as_array()
                .context("Missing stratagem reference")?
                .iter()
                .filter_map(|row| row["id"].as_u64().filter(|id| *id > 0).map(|id| json!(id)))
                .collect();
            let mut item_ids = catalog["progressionItemIds"]
                .as_object()
                .context("Missing progression catalog")?
                .clone();
            item_ids.insert("11".into(), json!(licenses));
            let attachments = catalog["attachmentUnlockIds"]
                .as_object()
                .context("Missing attachment unlock catalog")?;
            c.env("CPV_WAR_MITM_PORT", port.to_string())
                .env(
                    "CPV_ARMORY_WEAPON_CATALOG",
                    serde_json::to_string(&armory_weapon_catalog(&catalog)?)?,
                )
                .env("CPV_ARMORY_ITEM_IDS", serde_json::to_string(&item_ids)?)
                .env("CPV_ARMORY_STRATAGEMS", serde_json::to_string(&stratagems)?)
                .env("CPV_WARBOND_FALLBACK", serde_json::to_string(&warbond_fallback())?)
                .env("CPV_ITEM_CATEGORIES", serde_json::to_string(&item_categories())?)
                .env("CPV_PLANET_FALLBACK", serde_json::to_string(&planet_fallback())?)
                .env("CPV_ARMORY_ATTACHMENT_IDS", serde_json::to_string(attachments)?);
        }
        let mut child = platform::hidden(&mut c).spawn()?;
        let job = match platform::Job::new(&child) {
            Ok(j) => j,
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(e);
            }
        };
        self.child = Some(child);
        self.job = Some(job);
        self.session = now();
        self.preparing = prepare;
        self.status = "正在启动 / Starting".into();
        self.poll()
    }
    fn stop(&mut self) {
        let _ = fs::remove_file(self.root().join("steam-proxy.ini"));
        let _ = atomic_write(&self.root().join("stop.request"), b"stop");
        if let Some(mut child) = self.child.take() {
            for _ in 0..25 {
                if matches!(child.try_wait(), Ok(Some(_))) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            if matches!(child.try_wait(), Ok(None)) {
                let _ = child.kill();
            }
            let _ = child.wait();
        }
        self.job = None;
        self.preparing = false;
        self.status = "代理已停止，请重启游戏 / Proxy stopped; restart the game".into();
    }
    fn poll(&mut self) -> Result<Value> {
        let exited = if let Some(c) = self.child.as_mut() {
            c.try_wait()?.is_some()
        } else {
            false
        };
        if exited {
            self.child = None;
            self.job = None;
            let _ = fs::remove_file(self.root().join("steam-proxy.ini"));
            self.status = if self.preparing && self.cert().exists() {
                "隔离证书已生成，尚未安装信任 / Certificate generated, not trusted"
            } else {
                "代理已退出 / Proxy exited"
            }
            .into();
            self.preparing = false;
        }
        let mut health = read_json(&self.root().join("health.json")).unwrap_or(json!({}));
        let fresh = self.child.is_some()
            && health["updated"]
                .as_f64()
                .is_some_and(|n| n >= self.session && n <= now() + 5. && now() - n <= 15.);
        let ready = fresh && health["ready"] == true && !self.preparing;
        if ready {
            self.status =
                "代理就绪，等待游戏刷新战况 / Proxy ready; waiting for game status refresh".into();
        }
        if !fresh {
            health = json!({});
        }
        let trusted = platform::trusted(&self.cert());
        if ready && trusted {
            if let Some(port) = health["router_port"]
                .as_u64()
                .filter(|p| *p > 0 && *p < 65536)
            {
                let child = self.child.as_ref().unwrap();
                let pid = child.id();
                let started = platform::process_started(pid)?;
                let data = format!("[proxy]\r\nport={port}\r\npid={pid}\r\nstarted={started}\r\n");
                let path = self.root().join("steam-proxy.ini");
                if fs::read(&path).unwrap_or_default() != data.as_bytes() {
                    atomic_write(&path, data.as_bytes())?;
                }
            }
        } else {
            let _ = fs::remove_file(self.root().join("steam-proxy.ini"));
        }
        if self.child.is_some() && !self.preparing && !ready && now() - self.session > 45. {
            self.stop();
            self.status = "代理状态超时，已停止 / Proxy health timed out; stopped".into();
        }
        let stamp = fs::metadata(self.root().join("catalog.json"))
            .and_then(|m| m.modified())
            .ok();
        let planet_stamp = fs::metadata(self.root().join("planets.json"))
            .and_then(|m| m.modified())
            .ok();
        if stamp != self.catalog_stamp || planet_stamp != self.planet_stamp {
            self.catalog = catalog(&self.profile)?;
            self.catalog_stamp = stamp;
            self.planet_stamp = planet_stamp;
        }
        let catalog_updated = stamp
            .and_then(|s| s.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis());
        let planets_updated = planet_stamp
            .and_then(|s| s.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis());
        Ok(
            json!({"active":self.child.is_some()&&!self.preparing,"preparing":self.preparing,"ready":ready,"trusted":trusted,"certificateExists":self.cert().exists(),"health":health,"status":self.status,"catalogUpdated":catalog_updated,"planetsUpdated":planets_updated}),
        )
    }
    fn bridge(&self) -> Result<String> {
        let src = std::env::current_exe()?.with_file_name("cpv-steam-bridge.exe");
        let dst = self.root().join("steam-bridge.exe");
        let bytes = fs::read(src)?;
        if fs::read(&dst).unwrap_or_default() != bytes {
            atomic_write(&dst, &bytes)?;
        }
        Ok(format!("\"{}\" %command%", steam_option_path(&dst)))
    }
    fn request(&mut self, method: &str, args: Value) -> Result<Value> {
        match method {
            "bootstrap" => Ok(
                json!({"settings":self.settings,"targets":self.targets,"catalog":self.catalog,"state":self.poll()?,"version":diagnostics::VERSION,"diagnostics_directory":diagnostics::directory(&self.profile)}),
            ),
            "state" => self.poll(),
            "catalog" => {
                self.poll()?;
                Ok(self.catalog.clone())
            }
            "save_planet_catalog" => {
                save_planet_catalog(&self.profile, &args)?;
                self.catalog = catalog(&self.profile)?;
                Ok(self.catalog["planets"].clone())
            }
            "save_target" => {
                let target = &args["target"];
                let mut rows = self.targets.as_array().unwrap().clone();
                if let Some(i) = rows.iter().position(|t| t["planet"] == target["planet"]) {
                    rows[i] = target.clone();
                } else {
                    rows.push(target.clone());
                }
                self.persist(json!(rows))
            }
            "remove_target" => {
                let rows: Vec<_> = self
                    .targets
                    .as_array()
                    .unwrap()
                    .iter()
                    .filter(|t| t["planet"] != args["planet"])
                    .cloned()
                    .collect();
                self.persist(json!(rows))
            }
            "import" => {
                let path = args["path"]
                    .as_str()
                    .ok_or_else(|| anyhow::anyhow!("Missing path"))?;
                self.persist(import_document(read_json(Path::new(path))?)?)
            }
            "export" => {
                let path = args["path"]
                    .as_str()
                    .ok_or_else(|| anyhow::anyhow!("Missing path"))?;
                write_json(Path::new(path), &json!({"schema":2,"targets":self.targets}))?;
                Ok(json!(true))
            }
            "restore_backup" => {
                let v = read_json(&self.profile.join("war-targets.backup.json"))?;
                self.persist(import_document(v)?)
            }
            "inventory_preview" => {
                let path = self.root().join("inventory-preview.json");
                let saving = args.get("enabled").is_some();
                let mut plan = if saving {
                    args
                } else if path.exists() {
                    read_json(&path)?
                } else {
                    json!({"enabled":true,"items":[],"customization":[]})
                };
                if let Some(fields) = plan.as_object_mut() {
                    fields.remove("remove");
                }
                validate_inventory_preview(&plan)?;
                if saving {
                    write_json(&path, &plan)?;
                }
                Ok(plan)
            }
            "armory_catalog" => cpv_core::armory_catalog(&self.profile),
            "special" => {
                // Hidden feature: one command file goes to the running proxy, the
                // proxy signs and sends the request, the result file comes back.
                let action = args["action"]
                    .as_str()
                    .context("Missing special action")?;
                ensure!(
                    matches!(action, "status" | "coin" | "settle" | "identity"),
                    "Unknown special action"
                );
                let params = args.get("params").cloned().unwrap_or_else(|| json!({}));
                ensure!(params.is_object(), "Invalid special parameters");
                ensure!(
                    serde_json::to_vec(&params)?.len() <= 4096,
                    "Special parameters too large"
                );
                let id = format!("{:.0}-{}", now() * 1000., action);
                let command = json!({"id": id.clone(), "action": action, "params": params});
                let result = self.root().join("special-result.json");
                let _ = fs::remove_file(&result);
                write_json(&self.root().join("special-command.json"), &command)?;
                let deadline = std::time::Instant::now() + Duration::from_secs(8);
                while std::time::Instant::now() < deadline {
                    if let Ok(report) = read_json(&result) {
                        if report["id"] == json!(id) {
                            return Ok(report);
                        }
                    }
                    std::thread::sleep(Duration::from_millis(150));
                }
                Ok(json!({"id": id, "pending": true}))
            }
            "special_result" => {
                let path = self.root().join("special-result.json");
                if path.exists() {
                    Ok(read_json(&path)?)
                } else {
                    Ok(json!({}))
                }
            }
            "special_log" => {
                let path = self.root().join("special-log.json");
                let entries = if path.exists() {
                    read_json(&path)?.get("entries").cloned().unwrap_or_else(|| json!([]))
                } else {
                    json!([])
                };
                Ok(json!({"entries": entries}))
            }
            "settings" => {
                ensure!(args.is_object(), "Invalid settings");
                let mut next = self.settings.clone();
                for (key, value) in args.as_object().unwrap() {
                    match key.as_str() {
                        "language" => ensure!(
                            value == "zh" || value == "en" || value == "system",
                            "Invalid language"
                        ),
                        "uiMotion" => ensure!(value == "on" || value == "off", "Invalid interface motion"),
                        "theme" => ensure!(
                            value == "light" || value == "dark" || value == "system",
                            "Invalid theme"
                        ),
                        "material" => ensure!(
                            value == "frosted" || value == "solid",
                            "Invalid material"
                        ),
                        "opacity" => ensure!(
                            value.as_f64().is_some_and(|n| n >= 0.2 && n <= 1.),
                            "Invalid opacity"
                        ),
                        "accent" => {
                            integer(value, 0, 3)?;
                        }
                        "useSystemProxy" => {
                            ensure!(value.is_boolean(), "Invalid proxy switch");
                            ensure!(
                                self.child.is_none() || self.settings["useSystemProxy"] == *value,
                                "停止代理后再修改连接路线 / Stop proxy before changing route"
                            );
                        }
                        "runtime" => ensure!(value.is_string(), "Invalid runtime"),
                        "diagnostics" => ensure!(value.is_boolean(), "Invalid diagnostics switch"),
                        "specialUnlocked" => ensure!(value.is_boolean(), "Invalid hidden switch"),
                        "openDormantPlanets" => ensure!(value.is_boolean(), "Invalid dormant switch"),
                        "dormantOwner" => {
                            integer(value, 0, 4)?;
                        }
                        "dormantRace" => {
                            integer(value, 2, 4)?;
                        }
                        "trialStratagems" => {
                            let rows = value.as_array().context("Invalid trial list")?;
                            ensure!(rows.len() <= 3, "最多 3 个试用战备 / At most 3 trial stratagems");
                            for row in rows {
                                ensure!(
                                    row.as_u64().is_some_and(|id| id > 0 && id <= i32::MAX as u64),
                                    "Invalid trial effect id"
                                );
                            }
                        }
                        "trialsPlanet" => {
                            integer(value, 0, 10000)?;
                        }
                        "backgroundImage" | "backgroundVideo" | "backgroundVideoPreview" => ensure!(
                            value.is_null()
                                || value.as_str().is_some_and(|path| path.len() <= 32768),
                            "Invalid background path"
                        ),
                        "colorSource" | "palette" | "customColor" | "cardImages"
                        | "wallpaperOpacity" | "customColorOpacity"
                        | "backgroundBrightness" | "backgroundBlur" | "backgroundOverlay" | "backgroundX" | "backgroundY"
                        | "backgroundFit" | "backgroundOverlayColor" | "textScale" | "density" | "animations"
                        | "pauseVideoMinimized" | "pauseVideoGame" | "scheduledTheme" | "sidebarCollapsed" | "dayHour" | "nightHour" | "themePresets" => {
                            validate_appearance_setting(key, value)?;
                        }
                        _ => bail!("Unknown setting: {key}"),
                    };
                    next[key] = value.clone();
                }
                write_json(&self.profile.join("cpv-settings.json"), &next)?;
                self.settings = next;
                if self.child.is_some() && !self.preparing {
                    // The proxy re-reads the plan every tick, so refreshed
                    // options take effect without restarting the session.
                    self.plan(false)?;
                }
                Ok(self.settings.clone())
            }
            "start" => self.start(false),
            "diagnose" => {
                let state = self.poll()?;
                diagnostics::diagnose(&self.profile, &state)
            }
            "export_diagnostics" => {
                let path = args["path"]
                    .as_str()
                    .context("Missing diagnostic export path")?;
                let state = self.poll()?;
                let report = diagnostics::diagnose(&self.profile, &state)?;
                diagnostics::export(&self.profile, Path::new(path), report, &args["client"])?;
                Ok(json!(true))
            }
            "prepare_certificate" => self.start(true),
            "stop" => {
                self.stop();
                self.poll()
            }
            "install_certificate" => {
                ensure!(
                    self.cert().is_file(),
                    "请先生成证书 / Generate certificate first"
                );
                let thumb = platform::thumbprint(&self.cert())?;
                platform::install_certificate_elevated(&self.cert())?;
                self.settings["installedCa"] = json!(thumb);
                write_json(&self.profile.join("cpv-settings.json"), &self.settings)?;
                self.poll()
            }
            "remove_certificate" => {
                let thumb = self.settings["installedCa"]
                    .as_str()
                    .ok_or_else(|| anyhow::anyhow!("没有本程序安装记录 / No owned certificate"))?
                    .to_string();
                ensure!(
                    thumb.len() == 40 && thumb.chars().all(|c| c.is_ascii_hexdigit()),
                    "Invalid thumbprint"
                );
                platform::remove_certificate(&thumb)?;
                self.settings.as_object_mut().unwrap().remove("installedCa");
                write_json(&self.profile.join("cpv-settings.json"), &self.settings)?;
                self.poll()
            }
            "steam_options" => Ok(json!(self.bridge()?)),
            "launch_game" => {
                let state = self.poll()?;
                ensure!(
                    state["ready"] == true && state["trusted"] == true,
                    "请先开启代理并信任证书 / Start proxy and trust certificate first"
                );
                ensure!(
                    self.root().join("steam-bridge.exe").exists(),
                    "请先配置 Steam 启动选项 / Configure Steam launch options first"
                );
                platform::open_steam()?;
                Ok(json!(true))
            }
            "shutdown" => {
                self.stop();
                Ok(json!(true))
            }
            _ => bail!("Unknown method: {method}"),
        }
    }
}
impl Drop for Host {
    fn drop(&mut self) {
        if self.child.is_some() {
            self.stop();
        }
    }
}
fn default_profile() -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("CPV_PROFILE") {
        return Ok(PathBuf::from(path));
    }
    let mut candidates = Vec::new();
    if let Some(path) = std::env::var_os("LOCALAPPDATA") {
        candidates.push(PathBuf::from(path).join("CPV/RustProfile"));
    }
    if let Ok(path) = std::env::current_exe() {
        if let Some(dir) = path.parent() {
            candidates.push(dir.join(".CPV/Profile"));
        }
    }
    if let Some(path) = std::env::var_os("APPDATA") {
        candidates.push(PathBuf::from(path).join("CPV/RustProfile"));
    }
    for path in candidates {
        if fs::create_dir_all(&path).is_err() {
            continue;
        }
        let probe = path.join(format!(".cpv-write-check-{}", std::process::id()));
        if let Ok(file) = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&probe)
        {
            drop(file);
            let _ = fs::remove_file(probe);
            return Ok(path);
        }
    }
    bail!(
        "没有可写的配置目录，请设置 CPV_PROFILE / No writable configuration directory; set CPV_PROFILE"
    )
}
fn main() {
    #[cfg(windows)]
    {
        let args: Vec<_> = std::env::args_os().skip(1).collect();
        if args
            .first()
            .is_some_and(|arg| arg == "--install-certificate")
        {
            let code = if args.len() == 4 {
                platform::elevated_certificate_helper(
                    Path::new(&args[1]),
                    &args[2].to_string_lossy(),
                    &args[3].to_string_lossy(),
                )
            } else {
                87
            };
            std::process::exit(code as i32);
        }
    }

    let profile = match default_profile() {
        Ok(p) => p,
        Err(e) => {
            eprintln!("CPV startup: {e:#}");
            return;
        }
    };
    let diagnostic_dir = diagnostics::directory(&profile);
    diagnostics::record(
        &diagnostic_dir,
        "core.jsonl",
        "startup",
        json!({"version":diagnostics::VERSION,"os":std::env::consts::OS,"architecture":std::env::consts::ARCH}),
    );
    let mut host = match Host::new(profile) {
        Ok(h) => h,
        Err(e) => {
            diagnostics::record(
                &diagnostic_dir,
                "core.jsonl",
                "startup_error",
                json!({"error":diagnostics::safe(&format!("{e:#}"))}),
            );
            eprintln!("CPV startup: {e:#}");
            return;
        }
    };
    let input = io::stdin();
    let mut output = io::BufWriter::new(io::stdout().lock());
    for line in input.lock().lines() {
        let Ok(line) = line else { break };
        if line.len() > 8 * 1024 * 1024 {
            break;
        }
        let request: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(_) => continue,
        };
        let method = request["method"].as_str().unwrap_or("");
        let started = std::time::Instant::now();
        let response = match host.request(method, request["args"].clone()) {
            Ok(v) => json!({"id":request["id"],"result":v}),
            Err(e) => json!({"id":request["id"],"error":format!("{e:#}")}),
        };
        if response.get("error").is_some()
            || (host.settings["diagnostics"] == true && !["state", "catalog"].contains(&method))
        {
            diagnostics::record(
                &diagnostic_dir,
                "core.jsonl",
                "request",
                json!({"method":method,"ok":response.get("error").is_none(),"elapsed_ms":started.elapsed().as_millis(),"error":response.get("error").and_then(Value::as_str).map(diagnostics::safe)}),
            );
        }
        if serde_json::to_writer(&mut output, &response).is_err()
            || writeln!(output).is_err()
            || output.flush().is_err()
        {
            break;
        }
        if method == "shutdown" {
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn theme_settings_validate_nested_presets() {
        let valid = json!([{"name":"夜间","appearance":{
            "theme":"dark", "accent":0, "backgroundFit":"contain",
            "backgroundOverlayColor":"#123456", "backgroundBlur":12.0,
            "scheduledTheme":true, "dayHour":7, "nightHour":19,
            "backgroundVideo":null, "backgroundVideoPreview":null
        }}]);
        assert!(validate_appearance_setting("themePresets", &valid).is_ok());
        let invalid = json!([{"name":"bad","appearance":{"backgroundBlur":100}}]);
        assert!(validate_appearance_setting("themePresets", &invalid).is_err());
        assert!(validate_appearance_setting("dayHour", &json!(24)).is_err());
    }
    fn profile(label: &str) -> PathBuf {
        let p = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../build/rust-tests")
            .join(format!(
                "{label}-{}-{}",
                std::process::id(),
                (now() * 1000000.) as u64
            ));
        fs::create_dir_all(&p).unwrap();
        p.canonicalize().unwrap()
    }
    #[test]
    fn saved_state_survives_restart_without_starting_proxy() {
        let p = profile("persist");
        {
            let mut h = Host::new(p.clone()).unwrap();
            assert_eq!(h.poll().unwrap()["active"], false);
            h.persist(json!([{"planet":64,"effects":[1346,1431]}]))
                .unwrap();
            h.request(
                "settings",
                json!({
                    "language":"en","theme":"dark","material":"frosted",
                    "colorSource":"custom","palette":"vibrant","customColor":"#1778FF",
                    "customColorOpacity":0.8,"wallpaperOpacity":0.5,
                    "cardImages":{"64":"cover.png"}
                }),
            )
            .unwrap();
            assert!(h.request("settings", json!({"opacity":2})).is_err());
            assert!(h.request("settings", json!({"customColor":"#12"})).is_err());
            assert!(h.request("settings", json!({"cardImages":{"bad":"cover.png"}})).is_err());
        }
        let mut h = Host::new(p.clone()).unwrap();
        assert_eq!(h.targets[0]["effects"], json!([1346, 1431]));
        assert_eq!(h.settings["language"], "en");
        assert_eq!(h.settings["customColor"], "#1778FF");
        assert_eq!(h.settings["customColorOpacity"], 0.8);
        assert_eq!(h.settings["cardImages"]["64"], "cover.png");
        assert_eq!(h.poll().unwrap()["active"], false);
        drop(h);
        let settings_path = p.join("cpv-settings.json");
        let mut old_settings = read_json(&settings_path).unwrap();
        old_settings["material"] = json!("liquid");
        write_json(&settings_path, &old_settings).unwrap();
        let h = Host::new(p.clone()).unwrap();
        assert_eq!(h.settings["material"], "frosted");
        assert_eq!(h.settings["cardImages"]["64"], "cover.png");
        assert!(!p.join("war-proxy/steam-proxy.ini").exists());
        assert!(!h.cert().exists());
    }
    #[test]
    fn invalid_plan_preserves_saved_document() {
        let p = profile("invalid");
        let mut h = Host::new(p.clone()).unwrap();
        h.persist(json!([{"planet":1,"effects":[]}])).unwrap();
        let before = fs::read(p.join("war-targets.json")).unwrap();
        assert!(h.persist(json!([{"planet":-1,"effects":[]}])).is_err());
        assert_eq!(fs::read(p.join("war-targets.json")).unwrap(), before);
    }
    #[test]
    fn steam_option_never_uses_verbatim_prefix() {
        assert_eq!(
            steam_option_path(Path::new(r"\\?\C:\CPV\war-proxy\steam-bridge.exe")),
            r"C:\CPV\war-proxy\steam-bridge.exe"
        );
        assert_eq!(
            steam_option_path(Path::new(r"C:\CPV\steam-bridge.exe")),
            r"C:\CPV\steam-bridge.exe"
        );
        assert_eq!(
            steam_option_path(Path::new(r"\\server\share\steam-bridge.exe")),
            r"\\server\share\steam-bridge.exe"
        );
        let long = format!("C:\\{}\\steam-bridge.exe", "a".repeat(240));
        assert_eq!(
            steam_option_path(Path::new(&format!(r"\\?\{long}"))),
            format!(r"\\?\{long}")
        );
    }
    #[cfg(windows)]
    #[test]
    fn profile_exclusive_lock() {
        let p = profile("lock");
        let h = Host::new(p.clone()).unwrap();
        assert!(Host::new(p.clone()).is_err());
        drop(h);
        assert!(Host::new(p).is_ok());
    }
    #[test]
    fn corrupt_preferences_are_not_overwritten() {
        let p = profile("bad-settings");
        write_json(&p.join("cpv-settings.json"), &json!({"accent":99})).unwrap();
        assert!(Host::new(p.clone()).is_err());
        assert_eq!(
            read_json(&p.join("cpv-settings.json")).unwrap()["accent"],
            99
        );
    }
}
