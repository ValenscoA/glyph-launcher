# SigilNest RPM specification.
#
# Built from the shared staged release tree (no compilation here):
#   rpmbuild -bb sigilnest.spec \
#     --define "sigilnest_stage /path/to/stage" \
#     --define "sigilnest_version 0.1.0~alpha.4" \
#     --define "sigilnest_release 1" \
#     --define "sigilnest_arch x86_64" \
#     --define "_topdir /path/to/rpmbuild"
#
# The stage directory can also be supplied through the SIGILNEST_STAGE
# environment variable. Version and release default to the values in
# scripts/linux/common.sh (linux_version_rpm, linux_pkgrel); scripts/linux/
# build-rpm.sh always passes them explicitly.

%{!?sigilnest_version:%define sigilnest_version 0.1.0}
%{!?sigilnest_release:%define sigilnest_release 1}
%{!?sigilnest_arch:%define sigilnest_arch %{_target_cpu}}
%{!?sigilnest_stage:%define sigilnest_stage %{getenv:SIGILNEST_STAGE}}

Name:           sigilnest
Version:        %{sigilnest_version}
Release:        %{sigilnest_release}
Summary:        Open-source, cross-platform Minecraft launcher
License:        GPL-3.0-only
URL:            https://sigilnest.com
Packager:       SigilNest Contributors <sigilnest@users.noreply.github.com>
BuildArch:      %{sigilnest_arch}

# The release binaries are prebuilt in the shared staged tree; rpmbuild still
# generates runtime shared-library dependencies natively from their ELF
# headers (sonames and symbol versions), so no explicit Requires are needed.
AutoReqProv:    yes

%description
SigilNest is an open-source, cross-platform Minecraft launcher with a
Rune-first architecture, a native Rust host, and a Slint graphical interface.

It manages Minecraft instances, Fabric, Quilt, Forge and NeoForge loaders,
managed Adoptium Temurin Java runtimes, Microsoft device-code authentication,
and local offline accounts. User data is stored under the XDG data directory
($XDG_DATA_HOME/sigilnest, falling back to ~/.local/share/sigilnest).

%prep
# Nothing to prepare: binaries, desktop entry, icons, AppStream metadata and
# documentation come from the shared staged release tree.

%build
# Nothing to build: release binaries are produced once by
# scripts/linux/build-linux.sh in the Ubuntu 22.04 baseline rootfs.

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}
stage="%{sigilnest_stage}"
if [ -z "$stage" ] || [ ! -x "$stage/usr/bin/sigilnest" ]; then
    echo "sigilnest: staged tree not found; pass --define 'sigilnest_stage <path>' or set SIGILNEST_STAGE" >&2
    exit 1
fi
if [ ! -x "$stage/usr/bin/sigilnest-gui" ]; then
    echo "sigilnest: staged tree is missing usr/bin/sigilnest-gui" >&2
    exit 1
fi
cp -a "$stage/." %{buildroot}/
chmod 0755 %{buildroot}%{_bindir}/sigilnest %{buildroot}%{_bindir}/sigilnest-gui
find %{buildroot}%{_datadir} %{buildroot}%{_docdir} -type f -exec chmod 0644 {} +

%files
%{_bindir}/sigilnest
%{_bindir}/sigilnest-gui
%{_datadir}/applications/com.sigilnest.launcher.desktop
%{_datadir}/metainfo/com.sigilnest.launcher.metainfo.xml
%{_datadir}/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg
%{_datadir}/icons/hicolor/*/apps/com.sigilnest.launcher.png
%license %{_docdir}/sigilnest/LICENSE
%doc %{_docdir}/sigilnest/THIRD-PARTY.md
%doc %{_docdir}/sigilnest/README.md
%doc %{_docdir}/sigilnest/LINUX.md

%changelog
* Thu Dec 31 2026 SigilNest Contributors <sigilnest@users.noreply.github.com> - %{sigilnest_version}-%{sigilnest_release}
- Package SigilNest from the shared staged Linux release tree.
