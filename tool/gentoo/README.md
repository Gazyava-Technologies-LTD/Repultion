# Repultion · Gentoo

**English** · [Русский](README.ru.md) · [Latviešu](README.lv.md)

The `dev-util/repultion-bin` package installs the official x86-64 Linux bundle under `/opt/repultion` with a desktop entry and the `repultion` command. It needs glibc. Install the Antigravity language server separately in Repultion.

## Sync from GitHub Releases

Once the latest release includes `repultion-gentoo.zip`, use `app-eselect/eselect-repository` and Portage with `zipfile` support.

```sh
sudo eselect repository add repultion zipfile https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest/download/repultion-gentoo.zip
sudo emaint sync -r repultion
```

## Local repository

Before the first ZIP release, you can use the overlay from this checkout instead. From the repository root, copy the overlay into a dedicated local directory. Add the configuration once. Repeat the copy after updating your checkout. The checked-in ebuild installs v0.3, which predates the language selector.

```sh
sudo mkdir -p /var/db/repos/repultion-local /etc/portage/repos.conf
sudo cp -R tool/gentoo/. /var/db/repos/repultion-local/
sudo tee /etc/portage/repos.conf/repultion-local.conf <<'CONF'
[repultion]
location = /var/db/repos/repultion-local
auto-sync = no
CONF
```

Remove this local configuration before registering the syncable repository under the same name.

## Install and update

On stable amd64, add this line to `/etc/portage/package.accept_keywords` or a file inside that directory.

```text
dev-util/repultion-bin ~amd64
```

```sh
sudo emerge --ask --verbose dev-util/repultion-bin
repultion
```

Use Portage for updates. For a local copy, skip the sync command.

```sh
sudo emaint sync -r repultion
sudo emerge --ask --update dev-util/repultion-bin
```
