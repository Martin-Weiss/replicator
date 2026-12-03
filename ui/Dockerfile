# Base off the replicator image to ensure regctl and helm are available
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

USER root
RUN zypper refresh && zypper in -y python3 python3-pip tar gzip curl && zypper clean -a

WORKDIR /app
COPY ui/requirements.txt /app/ui/
RUN pip3 install --no-cache-dir -r /app/ui/requirements.txt

COPY ui/ /app/ui/
COPY *.sh /app/

EXPOSE 5000

CMD ["gunicorn", "-b", "0.0.0.0:5000", "ui.app:app"]