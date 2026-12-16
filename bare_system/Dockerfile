ARG DISTRO=ubuntu
ARG DISTRO_VERSION=22.04
# BASE_IMAGE decouples the pullable container image from the DISTRO token used
# for cache paths and in-container distro detection. Defaults to ${DISTRO}
# (ubuntu/almalinux pull directly), but RHEL-family tokens whose image name
# differs are overridden by run_rocm_build.sh (e.g. rhel -> redhat/ubi9,
# rocky -> rockylinux/rockylinux).
ARG BASE_IMAGE=${DISTRO}
FROM ${BASE_IMAGE}:${DISTRO_VERSION}

ARG DISTRO
ARG DISTRO_VERSION
ARG ROCM_VERSION
# Delta-release support: pre-install BASE_ROCM_VERSION before ROCM_VERSION and
# merge into a single tree at /opt/rocm-${ROCM_VERSION}. SUPERSEDES_VERSION
# triggers a tombstone modulefile that redirects rocm/<SUPERSEDES> to
# rocm/<ROCM_VERSION>. See bare_system/rocm_delta_releases.conf for the
# canonical mapping (e.g. 7.2.2 -> base 7.2.1).
ARG BASE_ROCM_VERSION=""
ARG SUPERSEDES_VERSION=""
ARG ROCM_INSTALLPATH
ARG AMDGPU_GFXMODEL
ARG PYTHON_VERSION
ARG USE_MAKEFILE
# When set to 1, rocm_setup.sh emits Cray-style Tcl modulefiles instead of Lmod
# .lua. The build host is a non-Cray container, so this can't be autodetected
# here; it is forwarded from run_rocm_build.sh (CRAY_SYSTEM / --cray-modules).
ARG CRAY_SYSTEM=""

LABEL maintainer="bob.robey@amd.com"

ENV HOME=/root
ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US
ENV LC_ALL=C
ENV SHELL=/bin/bash
ENV BASH_ENV=/etc/bash.bashrc
ENV DEBIAN_FRONTEND=noninteractive

# Adding render group early to avoid something else grabbing it and causing problems for slurm
#RUN groupadd render -g 109
#RUN groupadd renderalt -g 110

#RUN echo 'Acquire::http::Proxy "http://proxy.example.net:3128";'  > /etc/apt/apt.conf.d/99proxy && \
#    echo 'Acquire::https::Proxy "http://proxy.example.net:3128";' >> /etc/apt/apt.conf.d/99proxy

WORKDIR /tmp

COPY bare_system/bootstrap_os.sh /tmp/bootstrap_os.sh
RUN /tmp/bootstrap_os.sh && rm /tmp/bootstrap_os.sh

COPY rocm/scripts/lmod_setup.sh /tmp/lmod_setup.sh

RUN  /tmp/lmod_setup.sh && \
     rm /tmp/lmod_setup.sh

COPY rocm/sources/lua/bash.bashrc /tmp/bash.bashrc
RUN cat /tmp/bash.bashrc >> /etc/bash.bashrc && rm -f /tmp/bash.bashrc

SHELL ["/bin/bash", "-c"]

COPY extras/scripts/sshd_setup.sh /tmp/sshd_setup.sh
RUN  /tmp/sshd_setup.sh && rm /tmp/sshd_setup.sh

EXPOSE 22

COPY bare_system/adduser_os.sh /tmp/adduser_os.sh
RUN /tmp/adduser_os.sh && rm /tmp/adduser_os.sh

USER sysadmin

RUN sudo usermod -aG sudo sysadmin

RUN echo 'sysadmin ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/sysadmin
RUN sudo chmod 0440 /etc/sudoers.d/sysadmin

ENV HOME=/home/sysadmin
ENV USER=sysadmin
WORKDIR /home/sysadmin

ENV ROCM_VERSION=$ROCM_VERSION
ENV AMDGPU_GFXMODEL=$AMDGPU_GFXMODEL
ENV PYTHON_VERSION=$PYTHON_VERSION
ENV OMNITRACE_BUILD_FROM_SOURCE=1
ENV DISTRO=${DISTRO}
ENV DISTRO_VERSION=${DISTRO_VERSION}
ENV CRAY_SYSTEM=${CRAY_SYSTEM}

ADD bare_system bare_system
ADD bare_system/Makefile Makefile
ADD rocm rocm
ADD comm comm
ADD tools tools
ADD extras extras

# for VNC
ADD extras/image/etc  /etc
ADD extras/image/usr  /usr
ADD extras/image/home /home/sysadmin

RUN sudo chown -R sysadmin:sysadmin /home/sysadmin

RUN bare_system/main_setup.sh --rocm-version ${ROCM_VERSION} --rocm-install-path ${ROCM_INSTALLPATH} \
    --amdgpu-gfxmodel ${AMDGPU_GFXMODEL} --use-makefile ${USE_MAKEFILE} --python-version ${PYTHON_VERSION} \
    ${BASE_ROCM_VERSION:+--base-rocm-version ${BASE_ROCM_VERSION}} \
    ${SUPERSEDES_VERSION:+--supersedes ${SUPERSEDES_VERSION}}

ENTRYPOINT ["bash"]
