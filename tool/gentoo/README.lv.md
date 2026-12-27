# Repultion · Gentoo

[English](README.md) · [Русский](README.ru.md) · **Latviešu**

Pakotne `dev-util/repultion-bin` instalē oficiālo x86-64 Linux būvi mapē `/opt/repultion`, pievieno lietotņu izvēlnes ierakstu un komandu `repultion`. Nepieciešama glibc. Antigravity valodas serveri instalējiet atsevišķi lietotnē Repultion.

## Sinhronizācija ar GitHub Releases

Kad jaunākais laidiens ietver `repultion-gentoo.zip`, izmantojiet `app-eselect/eselect-repository` un Portage ar `zipfile` atbalstu.

```sh
sudo eselect repository add repultion zipfile https://github.com/Gazyava-Technologies-LTD/Repultion/releases/latest/download/repultion-gentoo.zip
sudo emaint sync -r repultion
```

## Lokālais repozitorijs

Pirms pirmā ZIP laidiena var izmantot šī repozitorija lokālo kopiju. No repozitorija saknes kopējiet pārklājumu atsevišķā mapē. Konfigurāciju izveidojiet vienreiz. Atkārtojiet kopēšanu pēc repozitorija atjaunināšanas. Iekļautais ebuild instalē v0.3, kas izlaista pirms valodas izvēles ieviešanas.

```sh
sudo mkdir -p /var/db/repos/repultion-local /etc/portage/repos.conf
sudo cp -R tool/gentoo/. /var/db/repos/repultion-local/
sudo tee /etc/portage/repos.conf/repultion-local.conf <<'CONF'
[repultion]
location = /var/db/repos/repultion-local
auto-sync = no
CONF
```

Pirms sinhronizējamā repozitorija pievienošanas ar to pašu nosaukumu noņemiet šo lokālo konfigurāciju.

## Instalēšana un atjaunināšana

Stabilajā amd64 sistēmā pievienojiet šo rindu failam `/etc/portage/package.accept_keywords` vai failam šajā mapē.

```text
dev-util/repultion-bin ~amd64
```

```sh
sudo emerge --ask --verbose dev-util/repultion-bin
repultion
```

Atjauniniet ar Portage. Lokālajai kopijai izlaidiet sinhronizācijas komandu.

```sh
sudo emaint sync -r repultion
sudo emerge --ask --update dev-util/repultion-bin
```
