# Ambiente local do blog: mesma versão do Hugo usada no CI (.github/workflows/pages.yml)
FROM golang:1.27-bookworm

ARG HUGO_VERSION=0.166.0
ARG TARGETARCH=amd64

RUN curl -fsSL -o /tmp/hugo.deb \
      "https://github.com/gohugoio/hugo/releases/download/v${HUGO_VERSION}/hugo_extended_${HUGO_VERSION}_linux-${TARGETARCH}.deb" \
 && dpkg -i /tmp/hugo.deb \
 && rm /tmp/hugo.deb

ENV HUGO_CACHEDIR=/tmp/hugo_cache
WORKDIR /src
EXPOSE 1313
ENTRYPOINT ["hugo"]
