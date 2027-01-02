Name:           arrera-repos
Version:        1.0
Release:        1%{?dist}
Summary:        Configuration du dépôt RPM Arrera Blue
License:        MIT
URL:            https://repos.arrera-software.fr
# Archive du dépôt Git « depots » au commit indiqué dans meta.toml
Source0:        %{name}-%{version}.tar.gz
BuildArch:      noarch

%global srcdir packages/arrera-repos

%description
Configure le dépôt RPM d'Arrera Blue (repos.arrera-software.fr) : fichier .repo
(canal stable activé, testing et debug désactivés, signatures toujours vérifiées),
clé publique de signature, et règle DNF5 autorisant le remplacement des paquets
des COPR Arrera par ceux du dépôt Arrera.

%prep
%autosetup -n %{name}-%{version}

%build
# Rien à compiler

%install
install -Dpm 0644 %{srcdir}/arrera.repo \
    %{buildroot}%{_sysconfdir}/yum.repos.d/arrera.repo
install -Dpm 0644 %{srcdir}/RPM-GPG-KEY-arrera \
    %{buildroot}%{_sysconfdir}/pki/rpm-gpg/RPM-GPG-KEY-arrera
install -Dpm 0644 %{srcdir}/50-arrera.conf \
    %{buildroot}%{_datadir}/dnf5/vendors.d/50-arrera.conf

%files
%config(noreplace) %{_sysconfdir}/yum.repos.d/arrera.repo
%{_sysconfdir}/pki/rpm-gpg/RPM-GPG-KEY-arrera
%dir %{_datadir}/dnf5/vendors.d
%{_datadir}/dnf5/vendors.d/50-arrera.conf

%changelog
* Sat Jan 02 2027 Baptiste Pauchet <baptiste.pauchet13@gmail.com> - 1.0-1
- Première version : dépôt repos.arrera-software.fr, clé AB5BF52C18EE93762B71AF7F3D4EE448E3256DB6,
  règle de fournisseur COPR Arrera -> arrera
