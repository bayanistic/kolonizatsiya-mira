import "reflect-metadata";
import { ValidationPipe } from "@nestjs/common";
import { NestFactory } from "@nestjs/core";
import { AppModule } from "./modules/app.module";
async function bootstrap(): Promise<void> {
 const app = await NestFactory.create(AppModule);
 app.setGlobalPrefix("api"); app.enableShutdownHooks();
 app.useGlobalPipes(new ValidationPipe({ whitelist: true, transform: true }));
 await app.listen(Number(process.env.API_PORT ?? 3000), "0.0.0.0");
}
void bootstrap();
