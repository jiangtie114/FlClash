use crate::service::hotspot_ics::{ConnectionState, IcsBackend, SharingState};
use anyhow::{anyhow, bail, Context, Result};
use std::collections::HashMap;
use std::ffi::OsStr;
use std::fs;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Sender, SyncSender};
use windows::core::{IUnknown, Interface, GUID, PCWSTR, PWSTR, VARIANT};
use windows::Win32::Foundation::{CloseHandle, LocalFree, BOOL, ERROR_SUCCESS, HLOCAL, MAX_PATH};
use windows::Win32::NetworkManagement::IpHelper::{
    ConvertInterfaceGuidToLuid, ConvertInterfaceLuidToIndex, FreeMibTable,
    GetUnicastIpAddressTable, MIB_UNICASTIPADDRESS_TABLE,
};
use windows::Win32::NetworkManagement::Ndis::NET_LUID_LH;
use windows::Win32::NetworkManagement::WindowsFirewall::{
    INetConnection, INetSharingManager, NetSharingManager, ICSSHARINGTYPE_PRIVATE,
    ICSSHARINGTYPE_PUBLIC, NCS_CONNECTED,
};
use windows::Win32::Networking::WinSock::AF_INET;
use windows::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, SetNamedSecurityInfoW, SE_FILE_OBJECT,
};
use windows::Win32::Security::{
    GetSecurityDescriptorDacl, DACL_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION,
    PSECURITY_DESCRIPTOR, PSID,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_ALL, COINIT_APARTMENTTHREADED,
};
use windows::Win32::System::Ole::IEnumVARIANT;
use windows::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};

enum Command {
    List(Sender<Result<Vec<ConnectionState>>>),
    SetSharing {
        guid: String,
        state: SharingState,
        reply: Sender<Result<()>>,
    },
    ProcessMatches {
        pid: u32,
        expected_name: String,
        install_dir: PathBuf,
        reply: Sender<Result<bool>>,
    },
}

pub struct WindowsIcsBackend {
    sender: SyncSender<Command>,
}

pub fn secure_transaction_directory(path: &Path) -> Result<()> {
    fs::create_dir_all(path)
        .with_context(|| format!("create protected ICS directory {}", path.display()))?;
    let canonical = fs::canonicalize(path)
        .with_context(|| format!("resolve protected ICS directory {}", path.display()))?;
    let parent = path
        .parent()
        .ok_or_else(|| anyhow!("protected ICS directory has no parent"))?;
    let expected = fs::canonicalize(parent)?.join(
        path.file_name()
            .ok_or_else(|| anyhow!("protected ICS directory has no name"))?,
    );
    if !path_eq(&canonical, &expected) {
        bail!("protected ICS directory resolves through a reparse point");
    }

    // Protected DACL: only LocalSystem and local Administrators can read or
    // modify the recovery snapshot; child transaction files inherit it.
    let descriptor_text = wide("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)");
    let path_text = wide(canonical.as_os_str());
    let mut descriptor = PSECURITY_DESCRIPTOR::default();
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            PCWSTR(descriptor_text.as_ptr()),
            1,
            &mut descriptor,
            None,
        )?;
    }
    struct DescriptorGuard(PSECURITY_DESCRIPTOR);
    impl Drop for DescriptorGuard {
        fn drop(&mut self) {
            unsafe {
                let _ = LocalFree(HLOCAL(self.0 .0));
            }
        }
    }
    let _guard = DescriptorGuard(descriptor);
    let mut present = BOOL::default();
    let mut defaulted = BOOL::default();
    let mut dacl = std::ptr::null_mut();
    unsafe {
        GetSecurityDescriptorDacl(descriptor, &mut present, &mut dacl, &mut defaulted)?;
    }
    if !present.as_bool() || dacl.is_null() {
        bail!("protected ICS directory descriptor has no DACL");
    }
    unsafe {
        SetNamedSecurityInfoW(
            PCWSTR(path_text.as_ptr()),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            PSID::default(),
            PSID::default(),
            Some(dacl),
            None,
        )
        .ok()
        .context("apply protected ICS directory DACL")?;
    }
    Ok(())
}

fn wide(value: impl AsRef<OsStr>) -> Vec<u16> {
    value.as_ref().encode_wide().chain(Some(0)).collect()
}

impl WindowsIcsBackend {
    pub fn new() -> Result<Self> {
        let (sender, receiver) = mpsc::sync_channel::<Command>(32);
        let (startup_sender, startup_receiver) = mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("flclash-ics-sta".to_string())
            .spawn(move || {
                let initialization = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.ok();
                let initialized = initialization.is_ok();
                let _ = startup_sender.send(initialization.map_err(anyhow::Error::from));
                if !initialized {
                    return;
                }
                while let Ok(command) = receiver.recv() {
                    match command {
                        Command::List(reply) => {
                            let _ = reply.send(list_connections());
                        }
                        Command::SetSharing { guid, state, reply } => {
                            let _ = reply.send(set_sharing(&guid, state));
                        }
                        Command::ProcessMatches {
                            pid,
                            expected_name,
                            install_dir,
                            reply,
                        } => {
                            let _ = reply.send(process_matches(pid, &expected_name, &install_dir));
                        }
                    }
                }
                unsafe { CoUninitialize() };
            })
            .context("start the dedicated ICS COM STA thread")?;
        startup_receiver
            .recv()
            .context("receive ICS COM thread startup result")??;
        Ok(Self { sender })
    }

    fn request<T>(&self, command: impl FnOnce(Sender<Result<T>>) -> Command) -> Result<T> {
        let (reply_sender, reply_receiver) = mpsc::channel();
        self.sender
            .send(command(reply_sender))
            .context("send command to ICS COM thread")?;
        reply_receiver
            .recv()
            .context("receive result from ICS COM thread")?
    }
}

impl IcsBackend for WindowsIcsBackend {
    fn list_connections(&self) -> Result<Vec<ConnectionState>> {
        self.request(Command::List)
    }

    fn set_sharing(&self, guid: &str, state: SharingState) -> Result<()> {
        self.request(|reply| Command::SetSharing {
            guid: guid.to_string(),
            state,
            reply,
        })
    }

    fn process_matches(&self, pid: u32, expected_name: &str, install_dir: &Path) -> Result<bool> {
        self.request(|reply| Command::ProcessMatches {
            pid,
            expected_name: expected_name.to_string(),
            install_dir: install_dir.to_path_buf(),
            reply,
        })
    }
}

fn sharing_manager() -> Result<INetSharingManager> {
    unsafe { CoCreateInstance(&NetSharingManager, None, CLSCTX_ALL) }
        .context("create Windows NetSharingManager")
}

fn enumerate_connections(manager: &INetSharingManager) -> Result<Vec<INetConnection>> {
    let collection =
        unsafe { manager.EnumEveryConnection() }.context("enumerate every network connection")?;
    let unknown = unsafe { collection._NewEnum() }.context("create connection enumerator")?;
    let enumerator: IEnumVARIANT = unknown.cast().context("cast connection enumerator")?;
    let mut connections = Vec::new();
    loop {
        let mut values = [VARIANT::default()];
        let mut fetched = 0;
        let result = unsafe { enumerator.Next(&mut values, &mut fetched) };
        if fetched == 0 {
            break;
        }
        if result.is_err() {
            return Err(anyhow!("enumerate network connection failed: {result:?}"));
        }
        let unknown = IUnknown::try_from(&values[0]).context("read network connection variant")?;
        connections.push(unknown.cast().context("cast INetConnection")?);
    }
    Ok(connections)
}

fn list_connections() -> Result<Vec<ConnectionState>> {
    let manager = sharing_manager()?;
    let addresses = ipv4_addresses_by_index()?;
    let mut states = Vec::new();
    for connection in enumerate_connections(&manager)? {
        let props = unsafe { manager.get_NetConnectionProps(&connection) }
            .context("read network connection properties")?;
        let guid = unsafe { props.Guid() }?.to_string();
        let normalized_guid = normalize_guid(&guid)?;
        let interface_index = interface_index_for_guid(&normalized_guid)?;
        let config = unsafe { manager.get_INetSharingConfigurationForINetConnection(&connection) }
            .context("read network sharing configuration")?;
        let sharing = if unsafe { config.SharingEnabled() }?.0 == 0 {
            SharingState::Disabled
        } else {
            let sharing_type = unsafe { config.SharingConnectionType() }?;
            if sharing_type == ICSSHARINGTYPE_PUBLIC {
                SharingState::Public
            } else if sharing_type == ICSSHARINGTYPE_PRIVATE {
                SharingState::Private
            } else {
                bail!("connection {normalized_guid} has an unknown ICS sharing type");
            }
        };
        states.push(ConnectionState {
            guid: format!("{{{normalized_guid}}}"),
            interface_index,
            name: unsafe { props.Name() }?.to_string(),
            device_name: unsafe { props.DeviceName() }?.to_string(),
            connected: unsafe { props.Status() }? == NCS_CONNECTED,
            ipv4_addresses: addresses.get(&interface_index).cloned().unwrap_or_default(),
            sharing,
        });
    }
    Ok(states)
}

fn set_sharing(target_guid: &str, state: SharingState) -> Result<()> {
    let manager = sharing_manager()?;
    let normalized_target = normalize_guid(target_guid)?;
    for connection in enumerate_connections(&manager)? {
        let props = unsafe { manager.get_NetConnectionProps(&connection) }?;
        let guid = normalize_guid(&unsafe { props.Guid() }?.to_string())?;
        if !guid.eq_ignore_ascii_case(&normalized_target) {
            continue;
        }
        let config = unsafe { manager.get_INetSharingConfigurationForINetConnection(&connection) }?;
        let enabled = unsafe { config.SharingEnabled() }?.0 != 0;
        let current_type = if enabled {
            Some(unsafe { config.SharingConnectionType() }?)
        } else {
            None
        };
        match state {
            SharingState::Disabled if enabled => unsafe { config.DisableSharing() }?,
            SharingState::Disabled => {}
            SharingState::Public if current_type == Some(ICSSHARINGTYPE_PUBLIC) => {}
            SharingState::Private if current_type == Some(ICSSHARINGTYPE_PRIVATE) => {}
            SharingState::Public => {
                if enabled {
                    unsafe { config.DisableSharing() }?;
                }
                unsafe { config.EnableSharing(ICSSHARINGTYPE_PUBLIC) }?;
            }
            SharingState::Private => {
                if enabled {
                    unsafe { config.DisableSharing() }?;
                }
                unsafe { config.EnableSharing(ICSSHARINGTYPE_PRIVATE) }?;
            }
        }
        return Ok(());
    }
    bail!("network connection {normalized_target} is unavailable")
}

fn normalize_guid(value: &str) -> Result<String> {
    let normalized = value
        .trim()
        .trim_start_matches('{')
        .trim_end_matches('}')
        .to_ascii_uppercase();
    if normalized.len() != 36 {
        bail!("invalid network connection GUID")
    }
    Ok(normalized)
}

fn interface_index_for_guid(guid: &str) -> Result<u32> {
    let guid = GUID::from(guid);
    let mut luid = NET_LUID_LH::default();
    let guid_result = unsafe { ConvertInterfaceGuidToLuid(&guid, &mut luid) };
    if guid_result != ERROR_SUCCESS {
        bail!("ConvertInterfaceGuidToLuid failed with {}", guid_result.0);
    }
    let mut interface_index = 0;
    let index_result = unsafe { ConvertInterfaceLuidToIndex(&luid, &mut interface_index) };
    if index_result != ERROR_SUCCESS || interface_index == 0 {
        bail!("ConvertInterfaceLuidToIndex failed with {}", index_result.0);
    }
    Ok(interface_index)
}

fn ipv4_addresses_by_index() -> Result<HashMap<u32, Vec<String>>> {
    let mut table: *mut MIB_UNICASTIPADDRESS_TABLE = std::ptr::null_mut();
    let result = unsafe { GetUnicastIpAddressTable(AF_INET, &mut table) };
    if result != ERROR_SUCCESS || table.is_null() {
        bail!("GetUnicastIpAddressTable failed with {}", result.0);
    }
    struct TableGuard(*mut MIB_UNICASTIPADDRESS_TABLE);
    impl Drop for TableGuard {
        fn drop(&mut self) {
            unsafe { FreeMibTable(self.0.cast()) };
        }
    }
    let _guard = TableGuard(table);
    let count = unsafe { (*table).NumEntries as usize };
    let first = unsafe { (*table).Table.as_ptr() };
    let rows = unsafe { std::slice::from_raw_parts(first, count) };
    let mut addresses = HashMap::<u32, Vec<String>>::new();
    for row in rows {
        let bytes = unsafe { row.Address.Ipv4.sin_addr.S_un.S_un_b };
        let address = format!(
            "{}.{}.{}.{}",
            bytes.s_b1, bytes.s_b2, bytes.s_b3, bytes.s_b4
        );
        addresses
            .entry(row.InterfaceIndex)
            .or_default()
            .push(address);
    }
    Ok(addresses)
}

fn process_matches(pid: u32, expected_name: &str, install_dir: &Path) -> Result<bool> {
    let process = match unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) } {
        Ok(process) => process,
        Err(_) => return Ok(false),
    };
    struct HandleGuard(windows::Win32::Foundation::HANDLE);
    impl Drop for HandleGuard {
        fn drop(&mut self) {
            let _ = unsafe { CloseHandle(self.0) };
        }
    }
    let _guard = HandleGuard(process);
    let mut buffer = vec![0u16; MAX_PATH as usize * 4];
    let mut size = buffer.len() as u32;
    if unsafe {
        QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            PWSTR(buffer.as_mut_ptr()),
            &mut size,
        )
    }
    .is_err()
    {
        return Ok(false);
    }
    let actual = PathBuf::from(String::from_utf16_lossy(&buffer[..size as usize]));
    let expected = install_dir.join(expected_name);
    Ok(path_eq(&actual, &expected))
}

fn path_eq(left: &Path, right: &Path) -> bool {
    left.to_string_lossy()
        .trim_start_matches(r"\\?\")
        .trim_end_matches(['\\', '/'])
        .eq_ignore_ascii_case(
            right
                .to_string_lossy()
                .trim_start_matches(r"\\?\")
                .trim_end_matches(['\\', '/']),
        )
}
