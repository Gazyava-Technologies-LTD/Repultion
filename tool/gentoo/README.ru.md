# Repultion · Gentoo

[English](README.md) · **Русский** · [Latviešu](README.lv.md)

Пакет `dev-util/repultion-bin` устанавливает официальную сборку Linux x86-64 в `/opt/repultion`, добавляет пункт меню и команду `repultion`. Требуется glibc. Сервер Antigravity устанавливается отдельно в Repultion.

## Синхронизация с GitHub Releases

Когда в последнем релизе появится `repultion-gentoo.zip`, используйте `app-eselect/eselect-repository` и Portage с поддержкой `zipfile`.

```sh
sudo eselect repository add repultion zipfile https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest/download/repultion-gentoo.zip
sudo emaint sync -r repultion
```

## Локальный репозиторий

До первого релиза с ZIP можно использовать локальный оверлей. Из корня репозитория скопируйте его в отдельный каталог. Добавьте конфигурацию один раз и повторяйте копирование после обновления исходников. Включённый ebuild устанавливает v0.3, выпущенную до появления переключателя языка.

```sh
sudo mkdir -p /var/db/repos/repultion-local /etc/portage/repos.conf
sudo cp -R tool/gentoo/. /var/db/repos/repultion-local/
sudo tee /etc/portage/repos.conf/repultion-local.conf <<'CONF'
[repultion]
location = /var/db/repos/repultion-local
auto-sync = no
CONF
```

Уберите локальную конфигурацию перед добавлением синхронизируемого репозитория с таким же именем.

## Установка и обновление

На стабильной ветке amd64 добавьте эту строку в `/etc/portage/package.accept_keywords` или файл в этом каталоге.

```text
dev-util/repultion-bin ~amd64
```

```sh
sudo emerge --ask --verbose dev-util/repultion-bin
repultion
```

Обновляйте пакет через Portage. Для локальной копии пропустите синхронизацию.

```sh
sudo emaint sync -r repultion
sudo emerge --ask --update dev-util/repultion-bin
```
