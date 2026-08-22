use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const TRANSACTION_SCHEMA_VERSION: u32 = 1;
const LEASE_TIMEOUT: Duration = Duration::from_secs(20);
const TUN_DEVICE_NAME: &str = "Meta Tunnel";
const HOTSPOT_DEVICE_NAME: &str = "Microsoft Wi-Fi Direct Virtual Adapter";
const HOTSPOT_ADDRESS: &str = "192.168.137.1";

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SharingState {
    Disabled,
    Public,
    Private,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConnectionState {
    pub guid: String,
    pub interface_index: u32,
    pub name: String,
    pub device_name: String,
    pub connected: bool,
    pub ipv4_addresses: Vec<String>,
    pub sharing: SharingState,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TransactionPhase {
    Prepared,
    Applying,
    Active,
    Restoring,
    Restored,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IcsTransaction {
    pub schema_version: u32,
    pub generation: u64,
    pub phase: TransactionPhase,
    pub original_connections: Vec<ConnectionState>,
    pub tun_guid: String,
    pub tun_interface_index: u32,
    pub hotspot_guid: String,
    pub hotspot_interface_index: u32,
    pub lease_id: String,
    pub app_pid: u32,
    pub core_pid: u32,
    pub created_unix_ms: u128,
    pub last_error: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct TransactionEnvelope {
    checksum: String,
    transaction: IcsTransaction,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplyRequest {
    pub app_pid: u32,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LeaseRequest {
    pub lease_id: String,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IcsOperationResponse {
    pub success: bool,
    pub state: String,
    pub lease_id: Option<String>,
    pub tun_guid: Option<String>,
    pub tun_interface_index: Option<u32>,
    pub hotspot_guid: Option<String>,
    pub hotspot_interface_index: Option<u32>,
    pub error: Option<String>,
}

impl IcsOperationResponse {
    fn inactive() -> Self {
        Self {
            success: true,
            state: "inactive".to_string(),
            lease_id: None,
            tun_guid: None,
            tun_interface_index: None,
            hotspot_guid: None,
            hotspot_interface_index: None,
            error: None,
        }
    }

    fn from_transaction(transaction: &IcsTransaction) -> Self {
        Self {
            success: true,
            state: phase_name(&transaction.phase).to_string(),
            lease_id: Some(transaction.lease_id.clone()),
            tun_guid: Some(transaction.tun_guid.clone()),
            tun_interface_index: Some(transaction.tun_interface_index),
            hotspot_guid: Some(transaction.hotspot_guid.clone()),
            hotspot_interface_index: Some(transaction.hotspot_interface_index),
            error: transaction.last_error.clone(),
        }
    }

    fn error(error: impl ToString) -> Self {
        Self {
            success: false,
            state: "error".to_string(),
            lease_id: None,
            tun_guid: None,
            tun_interface_index: None,
            hotspot_guid: None,
            hotspot_interface_index: None,
            error: Some(error.to_string()),
        }
    }
}

fn phase_name(phase: &TransactionPhase) -> &'static str {
    match phase {
        TransactionPhase::Prepared => "prepared",
        TransactionPhase::Applying => "applying",
        TransactionPhase::Active => "active",
        TransactionPhase::Restoring => "restoring",
        TransactionPhase::Restored => "restored",
    }
}

pub trait IcsBackend: Send + Sync {
    fn list_connections(&self) -> Result<Vec<ConnectionState>>;
    fn set_sharing(&self, guid: &str, state: SharingState) -> Result<()>;
    fn process_matches(&self, pid: u32, expected_name: &str, install_dir: &Path) -> Result<bool>;
}

#[derive(Debug)]
struct RuntimeState {
    transaction: Option<IcsTransaction>,
    last_heartbeat: Instant,
}

#[derive(Clone, Debug)]
struct TransactionStore {
    directory: PathBuf,
}

impl TransactionStore {
    fn new(directory: PathBuf) -> Self {
        Self { directory }
    }

    fn slot_path(&self, slot: char) -> PathBuf {
        self.directory.join(format!("ics-transaction-{slot}.json"))
    }

    fn load(&self) -> Result<Option<IcsTransaction>> {
        let mut transactions = Vec::new();
        for slot in ['a', 'b'] {
            let path = self.slot_path(slot);
            if !path.exists() {
                continue;
            }
            let bytes = match fs::read(&path) {
                Ok(bytes) => bytes,
                Err(_) => continue,
            };
            let envelope: TransactionEnvelope = match serde_json::from_slice(&bytes) {
                Ok(envelope) => envelope,
                Err(_) => continue,
            };
            let transaction_bytes = serde_json::to_vec(&envelope.transaction)?;
            if sha256_bytes(&transaction_bytes) != envelope.checksum
                || envelope.transaction.schema_version != TRANSACTION_SCHEMA_VERSION
            {
                continue;
            }
            transactions.push(envelope.transaction);
        }
        Ok(transactions
            .into_iter()
            .max_by_key(|value| value.generation))
    }

    fn save(&self, transaction: &IcsTransaction) -> Result<()> {
        fs::create_dir_all(&self.directory).with_context(|| {
            format!("create transaction directory {}", self.directory.display())
        })?;
        let transaction_bytes = serde_json::to_vec(transaction)?;
        let envelope = TransactionEnvelope {
            checksum: sha256_bytes(&transaction_bytes),
            transaction: transaction.clone(),
        };
        let bytes = serde_json::to_vec_pretty(&envelope)?;
        let slot = if transaction.generation & 1 == 0 {
            'a'
        } else {
            'b'
        };
        let path = self.slot_path(slot);
        let mut file = File::create(&path)
            .with_context(|| format!("create transaction slot {}", path.display()))?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        Ok(())
    }

    fn clear(&self) {
        for slot in ['a', 'b'] {
            let _ = fs::remove_file(self.slot_path(slot));
        }
    }
}

pub struct HotspotIcsCoordinator {
    backend: Arc<dyn IcsBackend>,
    store: TransactionStore,
    install_dir: PathBuf,
    state: Mutex<RuntimeState>,
}

impl HotspotIcsCoordinator {
    pub fn new(
        backend: Arc<dyn IcsBackend>,
        transaction_directory: PathBuf,
        install_dir: PathBuf,
    ) -> Result<Self> {
        let store = TransactionStore::new(transaction_directory);
        let transaction = store.load()?;
        Ok(Self {
            backend,
            store,
            install_dir,
            state: Mutex::new(RuntimeState {
                transaction,
                last_heartbeat: Instant::now(),
            }),
        })
    }

    pub fn recover_on_startup(&self) -> IcsOperationResponse {
        let mut state = self.state.lock().unwrap();
        if state.transaction.is_none() {
            return IcsOperationResponse::inactive();
        }
        match self.restore_locked(&mut state) {
            Ok(()) => IcsOperationResponse::inactive(),
            Err(error) => IcsOperationResponse::error(error),
        }
    }

    pub fn apply(&self, request: ApplyRequest, core_pid: u32) -> IcsOperationResponse {
        match self.apply_inner(request, core_pid) {
            Ok(response) => response,
            Err(error) => IcsOperationResponse::error(error),
        }
    }

    fn apply_inner(&self, request: ApplyRequest, core_pid: u32) -> Result<IcsOperationResponse> {
        if request.app_pid == 0 || core_pid == 0 {
            bail!("application and core process ids are required");
        }
        if !self
            .backend
            .process_matches(request.app_pid, "FlClash.exe", &self.install_dir)?
        {
            bail!("application process identity did not match the installed FlClash executable");
        }
        if !self
            .backend
            .process_matches(core_pid, "FlClashCore.exe", &self.install_dir)?
        {
            bail!("core process identity did not match the installed FlClashCore executable");
        }

        let mut state = self.state.lock().unwrap();
        if let Some(transaction) = state.transaction.clone() {
            if transaction.phase == TransactionPhase::Active
                && transaction.app_pid == request.app_pid
                && transaction.core_pid == core_pid
                && self.targets_are_healthy(&transaction)?
            {
                state.last_heartbeat = Instant::now();
                return Ok(IcsOperationResponse::from_transaction(&transaction));
            }
            self.restore_locked(&mut state)?;
        }

        let connections = self.backend.list_connections()?;
        let (tun, hotspot) = select_targets(&connections)?;
        let lease_id = make_lease_id(request.app_pid, core_pid, tun, hotspot);
        let mut transaction = IcsTransaction {
            schema_version: TRANSACTION_SCHEMA_VERSION,
            generation: 0,
            phase: TransactionPhase::Prepared,
            original_connections: connections.clone(),
            tun_guid: tun.guid.clone(),
            tun_interface_index: tun.interface_index,
            hotspot_guid: hotspot.guid.clone(),
            hotspot_interface_index: hotspot.interface_index,
            lease_id,
            app_pid: request.app_pid,
            core_pid,
            created_unix_ms: now_unix_ms(),
            last_error: None,
        };
        self.persist(&mut transaction)?;
        state.transaction = Some(transaction.clone());

        transaction.phase = TransactionPhase::Applying;
        self.persist(&mut transaction)?;
        state.transaction = Some(transaction.clone());

        if let Err(apply_error) = self.apply_desired(&transaction) {
            transaction.last_error = Some(apply_error.to_string());
            state.transaction = Some(transaction);
            let rollback_result = self.restore_locked(&mut state);
            return match rollback_result {
                Ok(()) => {
                    Err(apply_error.context("ICS apply failed and the original state was restored"))
                }
                Err(rollback_error) => Err(anyhow!(
                    "ICS apply failed: {apply_error}; rollback also failed: {rollback_error}"
                )),
            };
        }

        transaction.phase = TransactionPhase::Active;
        transaction.last_error = None;
        self.persist(&mut transaction)?;
        state.transaction = Some(transaction.clone());
        state.last_heartbeat = Instant::now();
        Ok(IcsOperationResponse::from_transaction(&transaction))
    }

    pub fn heartbeat(&self, request: LeaseRequest) -> IcsOperationResponse {
        let mut state = self.state.lock().unwrap();
        let Some(transaction) = state.transaction.clone() else {
            return IcsOperationResponse::error("no active ICS lease");
        };
        if transaction.phase != TransactionPhase::Active || transaction.lease_id != request.lease_id
        {
            return IcsOperationResponse::error("ICS lease did not match the active transaction");
        }
        state.last_heartbeat = Instant::now();
        IcsOperationResponse::from_transaction(&transaction)
    }

    pub fn restore(&self) -> IcsOperationResponse {
        let mut state = self.state.lock().unwrap();
        if state.transaction.is_none() {
            return IcsOperationResponse::inactive();
        }
        match self.restore_locked(&mut state) {
            Ok(()) => IcsOperationResponse::inactive(),
            Err(error) => IcsOperationResponse::error(error),
        }
    }

    pub fn watchdog_tick(&self) -> IcsOperationResponse {
        let mut state = self.state.lock().unwrap();
        let Some(transaction) = state.transaction.clone() else {
            return IcsOperationResponse::inactive();
        };
        let should_restore = transaction.phase != TransactionPhase::Active
            || state.last_heartbeat.elapsed() > LEASE_TIMEOUT
            || !self
                .backend
                .process_matches(transaction.app_pid, "FlClash.exe", &self.install_dir)
                .unwrap_or(false)
            || !self
                .backend
                .process_matches(transaction.core_pid, "FlClashCore.exe", &self.install_dir)
                .unwrap_or(false)
            || !self.targets_are_healthy(&transaction).unwrap_or(false);
        if !should_restore {
            return IcsOperationResponse::from_transaction(&transaction);
        }
        match self.restore_locked(&mut state) {
            Ok(()) => IcsOperationResponse::inactive(),
            Err(error) => IcsOperationResponse::error(error),
        }
    }

    pub fn status(&self) -> IcsOperationResponse {
        let state = self.state.lock().unwrap();
        state
            .transaction
            .as_ref()
            .map(IcsOperationResponse::from_transaction)
            .unwrap_or_else(IcsOperationResponse::inactive)
    }

    fn persist(&self, transaction: &mut IcsTransaction) -> Result<()> {
        transaction.generation = transaction.generation.saturating_add(1);
        self.store.save(transaction)
    }

    fn apply_desired(&self, transaction: &IcsTransaction) -> Result<()> {
        let connections = self.backend.list_connections()?;
        for connection in &connections {
            let expected = if guid_eq(&connection.guid, &transaction.tun_guid) {
                SharingState::Public
            } else if guid_eq(&connection.guid, &transaction.hotspot_guid) {
                SharingState::Private
            } else {
                SharingState::Disabled
            };
            if connection.sharing != SharingState::Disabled && connection.sharing != expected {
                self.backend
                    .set_sharing(&connection.guid, SharingState::Disabled)?;
            }
        }
        self.backend
            .set_sharing(&transaction.tun_guid, SharingState::Public)?;
        self.backend
            .set_sharing(&transaction.hotspot_guid, SharingState::Private)?;
        self.verify_desired(transaction)
    }

    fn verify_desired(&self, transaction: &IcsTransaction) -> Result<()> {
        let connections = self.backend.list_connections()?;
        let snapshot_guids: HashSet<String> = transaction
            .original_connections
            .iter()
            .map(|connection| normalize_guid(&connection.guid))
            .collect();
        for connection in connections
            .iter()
            .filter(|connection| snapshot_guids.contains(&normalize_guid(&connection.guid)))
        {
            let expected = if guid_eq(&connection.guid, &transaction.tun_guid) {
                SharingState::Public
            } else if guid_eq(&connection.guid, &transaction.hotspot_guid) {
                SharingState::Private
            } else {
                SharingState::Disabled
            };
            if connection.sharing != expected {
                bail!(
                    "connection {} did not reach expected sharing state {:?}",
                    connection.guid,
                    expected
                );
            }
        }
        self.targets_are_healthy(transaction).and_then(|healthy| {
            if healthy {
                Ok(())
            } else {
                bail!("target adapters are not healthy")
            }
        })
    }

    fn targets_are_healthy(&self, transaction: &IcsTransaction) -> Result<bool> {
        let connections = self.backend.list_connections()?;
        let tun = connections.iter().find(|connection| {
            guid_eq(&connection.guid, &transaction.tun_guid)
                && connection.interface_index == transaction.tun_interface_index
        });
        let hotspot = connections.iter().find(|connection| {
            guid_eq(&connection.guid, &transaction.hotspot_guid)
                && connection.interface_index == transaction.hotspot_interface_index
        });
        Ok(
            matches!(tun, Some(value) if is_tun(value) && value.sharing == SharingState::Public)
                && matches!(hotspot, Some(value) if is_hotspot(value) && value.sharing == SharingState::Private),
        )
    }

    fn restore_locked(&self, state: &mut RuntimeState) -> Result<()> {
        let Some(mut transaction) = state.transaction.clone() else {
            return Ok(());
        };
        transaction.phase = TransactionPhase::Restoring;
        self.persist(&mut transaction)?;
        state.transaction = Some(transaction.clone());

        let restore_result = self.restore_snapshot(&transaction);
        if let Err(error) = restore_result {
            transaction.last_error = Some(error.to_string());
            self.persist(&mut transaction)?;
            state.transaction = Some(transaction);
            return Err(error);
        }

        transaction.phase = TransactionPhase::Restored;
        transaction.last_error = None;
        self.persist(&mut transaction)?;
        state.transaction = Some(transaction);
        self.store.clear();
        state.transaction = None;
        Ok(())
    }

    fn restore_snapshot(&self, transaction: &IcsTransaction) -> Result<()> {
        let original: HashMap<String, &ConnectionState> = transaction
            .original_connections
            .iter()
            .map(|connection| (normalize_guid(&connection.guid), connection))
            .collect();
        let current = self.backend.list_connections()?;
        let current_by_guid: HashMap<String, &ConnectionState> = current
            .iter()
            .map(|connection| (normalize_guid(&connection.guid), connection))
            .collect();

        for (guid, original_connection) in &original {
            let Some(current_connection) = current_by_guid.get(guid) else {
                if original_connection.sharing != SharingState::Disabled
                    && !missing_hotspot_private_is_safe(transaction, original_connection)
                {
                    bail!(
                        "original shared connection {} is temporarily unavailable",
                        guid
                    );
                }
                continue;
            };
            if current_connection.sharing != SharingState::Disabled
                && current_connection.sharing != original_connection.sharing
            {
                self.backend
                    .set_sharing(&current_connection.guid, SharingState::Disabled)?;
            }
        }

        for expected in [SharingState::Public, SharingState::Private] {
            for original_connection in transaction
                .original_connections
                .iter()
                .filter(|connection| connection.sharing == expected)
            {
                if !current_by_guid.contains_key(&normalize_guid(&original_connection.guid))
                    && missing_hotspot_private_is_safe(transaction, original_connection)
                {
                    continue;
                }
                self.backend
                    .set_sharing(&original_connection.guid, expected.clone())?;
            }
        }

        let restored = self.backend.list_connections()?;
        let restored_by_guid: HashMap<String, &ConnectionState> = restored
            .iter()
            .map(|connection| (normalize_guid(&connection.guid), connection))
            .collect();
        for original_connection in &transaction.original_connections {
            match restored_by_guid.get(&normalize_guid(&original_connection.guid)) {
                Some(connection) if connection.sharing == original_connection.sharing => {}
                Some(connection) => bail!(
                    "connection {} restored to {:?}, expected {:?}",
                    connection.guid,
                    connection.sharing,
                    original_connection.sharing
                ),
                None if original_connection.sharing == SharingState::Disabled
                    || missing_hotspot_private_is_safe(transaction, original_connection) => {}
                None => bail!(
                    "original shared connection {} is unavailable after restore",
                    original_connection.guid
                ),
            }
        }
        Ok(())
    }
}

fn missing_hotspot_private_is_safe(
    transaction: &IcsTransaction,
    connection: &ConnectionState,
) -> bool {
    connection.sharing == SharingState::Private
        && guid_eq(&connection.guid, &transaction.hotspot_guid)
        && is_hotspot(connection)
}

fn select_targets(connections: &[ConnectionState]) -> Result<(&ConnectionState, &ConnectionState)> {
    let tun_candidates: Vec<&ConnectionState> =
        connections.iter().filter(|value| is_tun(value)).collect();
    let hotspot_candidates: Vec<&ConnectionState> = connections
        .iter()
        .filter(|value| is_hotspot(value))
        .collect();
    if tun_candidates.len() != 1 {
        bail!(
            "expected exactly one active FlClash TUN adapter, found {}",
            tun_candidates.len()
        );
    }
    if hotspot_candidates.len() != 1 {
        bail!(
            "expected exactly one active Windows mobile hotspot adapter, found {}",
            hotspot_candidates.len()
        );
    }
    let tun = tun_candidates[0];
    let hotspot = hotspot_candidates[0];
    if guid_eq(&tun.guid, &hotspot.guid) || tun.interface_index == hotspot.interface_index {
        bail!("TUN and hotspot adapter identities overlap");
    }
    Ok((tun, hotspot))
}

fn is_tun(connection: &ConnectionState) -> bool {
    connection.connected
        && connection.device_name.eq_ignore_ascii_case(TUN_DEVICE_NAME)
        && connection
            .ipv4_addresses
            .iter()
            .any(|address| address.starts_with("198.18."))
        && valid_identity(connection)
}

fn is_hotspot(connection: &ConnectionState) -> bool {
    connection.connected
        && connection.device_name.starts_with(HOTSPOT_DEVICE_NAME)
        && connection
            .ipv4_addresses
            .iter()
            .any(|address| address == HOTSPOT_ADDRESS)
        && valid_identity(connection)
}

fn valid_identity(connection: &ConnectionState) -> bool {
    connection.interface_index > 0
        && normalize_guid(&connection.guid).len() == 36
        && connection.guid.contains('-')
}

fn guid_eq(left: &str, right: &str) -> bool {
    normalize_guid(left) == normalize_guid(right)
}

fn normalize_guid(value: &str) -> String {
    value
        .trim()
        .trim_start_matches('{')
        .trim_end_matches('}')
        .to_ascii_uppercase()
}

fn make_lease_id(
    app_pid: u32,
    core_pid: u32,
    tun: &ConnectionState,
    hotspot: &ConnectionState,
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(now_unix_ms().to_le_bytes());
    hasher.update(app_pid.to_le_bytes());
    hasher.update(core_pid.to_le_bytes());
    hasher.update(tun.guid.as_bytes());
    hasher.update(hotspot.guid.as_bytes());
    format!("{:x}", hasher.finalize())
}

fn sha256_bytes(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    format!("{:x}", hasher.finalize())
}

fn now_unix_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
}

pub fn default_transaction_directory() -> PathBuf {
    std::env::var_os("ProgramData")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"))
        .join("FlClashHelperService")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[derive(Default)]
    struct FakeBackend {
        connections: Mutex<Vec<ConnectionState>>,
        processes_alive: AtomicBool,
        fail_next_change: AtomicBool,
    }

    impl FakeBackend {
        fn new(connections: Vec<ConnectionState>) -> Self {
            Self {
                connections: Mutex::new(connections),
                processes_alive: AtomicBool::new(true),
                fail_next_change: AtomicBool::new(false),
            }
        }
    }

    impl IcsBackend for FakeBackend {
        fn list_connections(&self) -> Result<Vec<ConnectionState>> {
            Ok(self.connections.lock().unwrap().clone())
        }

        fn set_sharing(&self, guid: &str, state: SharingState) -> Result<()> {
            if self.fail_next_change.swap(false, Ordering::SeqCst) {
                bail!("injected change failure");
            }
            let mut connections = self.connections.lock().unwrap();
            if state == SharingState::Public {
                for connection in connections.iter_mut() {
                    if connection.sharing == SharingState::Public {
                        connection.sharing = SharingState::Disabled;
                    }
                }
            }
            let connection = connections
                .iter_mut()
                .find(|connection| guid_eq(&connection.guid, guid))
                .ok_or_else(|| anyhow!("missing connection"))?;
            connection.sharing = state;
            Ok(())
        }

        fn process_matches(
            &self,
            _pid: u32,
            _expected_name: &str,
            _install_dir: &Path,
        ) -> Result<bool> {
            Ok(self.processes_alive.load(Ordering::SeqCst))
        }
    }

    fn connection(
        guid: &str,
        index: u32,
        device_name: &str,
        address: &str,
        sharing: SharingState,
    ) -> ConnectionState {
        ConnectionState {
            guid: guid.to_string(),
            interface_index: index,
            name: device_name.to_string(),
            device_name: device_name.to_string(),
            connected: true,
            ipv4_addresses: vec![address.to_string()],
            sharing,
        }
    }

    fn test_connections() -> Vec<ConnectionState> {
        vec![
            connection(
                "{11111111-1111-1111-1111-111111111111}",
                6,
                "Intel Ethernet",
                "192.168.1.80",
                SharingState::Public,
            ),
            connection(
                "{22222222-2222-2222-2222-222222222222}",
                53,
                TUN_DEVICE_NAME,
                "198.18.0.1",
                SharingState::Disabled,
            ),
            connection(
                "{33333333-3333-3333-3333-333333333333}",
                20,
                "Microsoft Wi-Fi Direct Virtual Adapter #2",
                HOTSPOT_ADDRESS,
                SharingState::Private,
            ),
        ]
    }

    fn temp_directory(name: &str) -> PathBuf {
        let directory = std::env::temp_dir().join(format!(
            "flclash-helper-{name}-{}-{}",
            std::process::id(),
            now_unix_ms()
        ));
        fs::create_dir_all(&directory).unwrap();
        directory
    }

    #[test]
    fn apply_and_restore_round_trip_original_ics_state() {
        let original = test_connections();
        let backend = Arc::new(FakeBackend::new(original.clone()));
        let directory = temp_directory("round-trip");
        let coordinator = HotspotIcsCoordinator::new(
            backend.clone(),
            directory.clone(),
            PathBuf::from(r"C:\FlClash"),
        )
        .unwrap();

        let applied = coordinator.apply(ApplyRequest { app_pid: 10 }, 11);
        assert!(applied.success, "{:?}", applied.error);
        let active = backend.list_connections().unwrap();
        assert_eq!(active[0].sharing, SharingState::Disabled);
        assert_eq!(active[1].sharing, SharingState::Public);
        assert_eq!(active[2].sharing, SharingState::Private);

        let restored = coordinator.restore();
        assert!(restored.success, "{:?}", restored.error);
        assert_eq!(backend.list_connections().unwrap(), original);
        assert!(coordinator.status().success);
        assert_eq!(coordinator.status().state, "inactive");
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn partial_apply_failure_rolls_back_immediately() {
        let original = test_connections();
        let backend = Arc::new(FakeBackend::new(original.clone()));
        backend.fail_next_change.store(true, Ordering::SeqCst);
        let directory = temp_directory("rollback");
        let coordinator = HotspotIcsCoordinator::new(
            backend.clone(),
            directory.clone(),
            PathBuf::from(r"C:\FlClash"),
        )
        .unwrap();

        let response = coordinator.apply(ApplyRequest { app_pid: 10 }, 11);
        assert!(!response.success);
        assert_eq!(backend.list_connections().unwrap(), original);
        assert_eq!(coordinator.status().state, "inactive");
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn startup_recovers_latest_valid_transaction_when_other_slot_is_corrupt() {
        let original = test_connections();
        let backend = Arc::new(FakeBackend::new(original.clone()));
        let directory = temp_directory("startup");
        let coordinator = HotspotIcsCoordinator::new(
            backend.clone(),
            directory.clone(),
            PathBuf::from(r"C:\FlClash"),
        )
        .unwrap();
        assert!(coordinator.apply(ApplyRequest { app_pid: 10 }, 11).success);
        fs::write(directory.join("ics-transaction-b.json"), b"corrupt").unwrap();

        let restarted = HotspotIcsCoordinator::new(
            backend.clone(),
            directory.clone(),
            PathBuf::from(r"C:\FlClash"),
        )
        .unwrap();
        assert!(restarted.recover_on_startup().success);
        assert_eq!(backend.list_connections().unwrap(), original);
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn restore_succeeds_after_windows_removes_the_hotspot_connection() {
        let original = test_connections();
        let backend = Arc::new(FakeBackend::new(original));
        let directory = temp_directory("hotspot-removed");
        let coordinator = HotspotIcsCoordinator::new(
            backend.clone(),
            directory.clone(),
            PathBuf::from(r"C:\FlClash"),
        )
        .unwrap();
        assert!(coordinator.apply(ApplyRequest { app_pid: 10 }, 11).success);
        backend
            .connections
            .lock()
            .unwrap()
            .retain(|connection| !connection.device_name.starts_with(HOTSPOT_DEVICE_NAME));

        let restored = coordinator.restore();
        assert!(restored.success, "{:?}", restored.error);
        let connections = backend.list_connections().unwrap();
        assert_eq!(connections[0].sharing, SharingState::Public);
        assert_eq!(connections[1].sharing, SharingState::Disabled);
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn target_selection_rejects_ambiguous_tun_adapters() {
        let mut connections = test_connections();
        connections.push(connection(
            "{44444444-4444-4444-4444-444444444444}",
            54,
            TUN_DEVICE_NAME,
            "198.18.0.5",
            SharingState::Disabled,
        ));
        assert!(select_targets(&connections).is_err());
    }

    #[test]
    fn watchdog_restores_when_managed_process_dies() {
        let original = test_connections();
        let backend = Arc::new(FakeBackend::new(original.clone()));
        let directory = temp_directory("process-death");
        let coordinator = HotspotIcsCoordinator::new(
            backend.clone(),
            directory.clone(),
            PathBuf::from(r"C:\FlClash"),
        )
        .unwrap();
        assert!(coordinator.apply(ApplyRequest { app_pid: 10 }, 11).success);

        backend.processes_alive.store(false, Ordering::SeqCst);
        let response = coordinator.watchdog_tick();

        assert!(response.success, "{:?}", response.error);
        assert_eq!(response.state, "inactive");
        assert_eq!(backend.list_connections().unwrap(), original);
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn failed_restore_remains_pending_and_watchdog_retries() {
        let original = test_connections();
        let backend = Arc::new(FakeBackend::new(original.clone()));
        let directory = temp_directory("restore-retry");
        let coordinator = HotspotIcsCoordinator::new(
            backend.clone(),
            directory.clone(),
            PathBuf::from(r"C:\FlClash"),
        )
        .unwrap();
        assert!(coordinator.apply(ApplyRequest { app_pid: 10 }, 11).success);

        backend.fail_next_change.store(true, Ordering::SeqCst);
        let first_restore = coordinator.restore();
        assert!(!first_restore.success);
        assert_eq!(coordinator.status().state, "restoring");
        assert!(directory.join("ics-transaction-a.json").exists());

        let retried = coordinator.watchdog_tick();
        assert!(retried.success, "{:?}", retried.error);
        assert_eq!(retried.state, "inactive");
        assert_eq!(backend.list_connections().unwrap(), original);
        let _ = fs::remove_dir_all(directory);
    }
}
