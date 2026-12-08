FROM pagila

WORKDIR /usr/src/pgcopydb
COPY ./copydb.sh ./drop-connection.gdb ./

USER docker
CMD ["bash", "/usr/src/pgcopydb/copydb.sh"]
