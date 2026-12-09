use std::io::Read;
use std::path::Path;
use std::time::Duration;

use anyhow::{anyhow, bail};
use maxima::content::{downloader::ZipDownloader, ContentService};

const BFII_COMPATIBILITY_BUILD: &str = "/shift/star_wars_battlefront/wshotfix/patch__ww_retail_denuvo/wshotfixpcpatch__ww_retail_denuvoproduction_4__win32_patch_retail_5404507718212_42952df2ca746424dae08508a9363ee16.zip";
pub(super) const BFII_EXE: &str = "starwarsbattlefrontii.exe";
pub(super) const KYBER_BFII_EXE: &str = "kyber_starwarsbattlefrontii.exe";
// The same immutable executable revision accepted by MaximaBackgroundService.
const SUPPORTED_BFII_SHA256: &str = "7880e40d79e981b064baaf06f10785601222c6e227a656b70112c24b1f82e2ce";

pub(super) async fn is_supported_executable(path: &std::path::Path) -> anyhow::Result<bool> {
    let path = path.to_owned();
    tokio::task::spawn_blocking(move || {
        let mut executable = match std::fs::File::open(&path) {
            Ok(executable) => executable,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(error.into()),
        };
        let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
        let mut buffer = vec![0; 65536];
        loop {
            let count = executable.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            digest.update(&buffer[..count]);
        }
        let hash: String = digest.finish().as_ref().iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        Ok(hash == SUPPORTED_BFII_SHA256)
    }).await?
}

pub(super) async fn supported_game_path(original: &Path) -> anyhow::Result<std::path::PathBuf> {
    if !original.is_file() {
        bail!("Game not installed: {}", original.display());
    }
    let compatible = original.with_file_name(KYBER_BFII_EXE);
    if original != compatible && is_supported_executable(&compatible).await? {
        return Ok(compatible);
    }
    if is_supported_executable(original).await? {
        return Ok(original.to_owned());
    }
    bail!("KYBER_GAME_COMPATIBILITY_REQUIRED");
}

pub(super) async fn install_compatibility(
    service: ContentService,
    offer_id: &str,
    directory: &Path,
) -> anyhow::Result<()> {
    let destination = directory.join(KYBER_BFII_EXE);
    if is_supported_executable(&destination).await? {
        return Ok(());
    }
    if destination.exists() {
        bail!("{} has an unexpected SHA-256. Move it out of the game folder before retrying.", destination.display());
    }
    let staging = tempfile::tempdir_in(directory).map_err(|error| {
        anyhow!("Cannot write to the game folder {}: {error}", directory.display())
    })?;

    let download = async {
        let url = service.download_url(offer_id, Some(BFII_COMPATIBILITY_BUILD))
            .await.map_err(|_| anyhow!("EA did not provide the Kyber compatibility download"))?;
        let downloader = ZipDownloader::new(offer_id, url.url(), staging.path().to_path_buf())
            .await.map_err(|_| anyhow!("Cannot open the EA compatibility download"))?;
        let entry = downloader.manifest().entries().iter()
            .find(|entry| entry.name().as_str() == BFII_EXE)
            .ok_or_else(|| anyhow!("EA compatibility download does not contain Battlefront II"))?;
        downloader.download_single_file(entry, None).await
            .map_err(|_| anyhow!("EA compatibility download failed"))
    };
    tokio::time::timeout(Duration::from_secs(180), download)
        .await.map_err(|_| anyhow!("EA compatibility download timed out"))??;

    let downloaded = staging.path().join(BFII_EXE);
    if !is_supported_executable(&downloaded).await? {
        bail!("EA compatibility download has an unexpected SHA-256");
    }
    tokio::task::spawn_blocking(move || -> anyhow::Result<()> {
        let mut verified = tempfile::NamedTempFile::new_in(staging.path())?;
        std::io::copy(&mut std::fs::File::open(downloaded)?, verified.as_file_mut())?;
        verified.as_file_mut().sync_all()?;
        verified.persist_noclobber(destination)?;
        Ok(())
    }).await??;
    Ok(())
}
